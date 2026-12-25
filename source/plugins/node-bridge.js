'use strict';

const fs = require('node:fs');
const path = require('node:path');
const readline = require('node:readline');

const routes = [];
const middlewares = [];
const listeners = new Map();
const registeredPlugins = new Map();
let loaded = false;
let config = {};
let db = null;

function registerRoute(method, routePath, handler, dashboard = false, middleware = []) {
    if (typeof handler !== 'function' || !routePath) return;
    routes.push({
        method: String(method || 'get').toUpperCase(),
        path: routePath,
        dashboard,
        middleware: [...middleware],
        handler
    });
}

function createHooks() {
    const on = (name, callback) => {
        const values = listeners.get(name) || [];
        values.push(callback);
        listeners.set(name, values);
        return callback;
    };
    return {
        on,
        once(name, callback) {
            const wrapper = (...args) => {
                this.off(name, wrapper);
                return callback(...args);
            };
            return on(name, wrapper);
        },
        off(name, callback) {
            listeners.set(name, (listeners.get(name) || []).filter(value => value !== callback));
        },
        register(name, callback, metadata = {}) {
            on(name, callback);
            registeredPlugins.set(callback, { name, metadata });
            return callback;
        },
        trigger(name, payload = {}, context = {}) {
            let current = payload;
            for (const callback of listeners.get(name) || []) {
                try {
                    const result = callback(current, context, this);
                    if (result !== undefined) current = result;
                    if (result === false) break;
                } catch (error) {
                    process.stderr.write(`Plugin hook failed (${name}): ${error.message || error}\n`);
                }
            }
            return current;
        },
        async triggerAsync(name, payload = {}, context = {}) {
            let current = payload;
            for (const callback of listeners.get(name) || []) {
                try {
                    const result = await callback(current, context, this);
                    if (result !== undefined) current = result;
                    if (result === false) break;
                } catch (error) {
                    process.stderr.write(`Plugin hook failed (${name}): ${error.message || error}\n`);
                }
            }
            return current;
        },
        use(middleware) {
            if (typeof middleware === 'function') middlewares.push(middleware);
            return middleware;
        },
        addEndpoint(definition) {
            if (!definition || !definition.path || typeof definition.handler !== 'function')
                throw new TypeError('Plugin endpoint must include path and handler');
            registerRoute(definition.method || 'GET', definition.path, definition.handler,
                false, definition.middleware || []);
            return definition;
        },
        addDashboardRoute(definition) {
            if (!definition || !definition.path || typeof definition.handler !== 'function')
                throw new TypeError('Dashboard route must include path and handler');
            const prefix = config.dashboard?.path || '/dashboard';
            const routePath = definition.path.startsWith('/') ? definition.path : `/${definition.path}`;
            registerRoute(definition.method || 'GET', `${prefix}${routePath}`,
                definition.handler, true, definition.middleware || []);
            return definition;
        },
        plugins: registeredPlugins,
        get loadedPluginCount() { return registeredPlugins.size; }
    };
}

const hooks = createHooks();

function makeApp() {
    const app = {
        locals: { config },
        set() { return app; },
        use(...args) {
            const middleware = args[args.length - 1];
            if (typeof middleware === 'function') middlewares.push(middleware);
            return app;
        }
    };
    for (const method of ['get', 'post', 'put', 'patch', 'delete', 'all']) {
        app[method] = (routePath, ...handlers) => {
            const final = handlers.pop();
            const dashboardBase = config.dashboard?.path || '/dashboard';
            const isDashboard = String(routePath).startsWith(`${dashboardBase}/`);
            registerRoute(method, routePath, final, isDashboard, handlers);
            return app;
        };
    }
    return app;
}

function pluginUtils() {
    const clean = value => String(value ?? '').replace(/[|~:#)]/g, ' ').replace(/\s+/g, ' ').trim();
    const sha1 = require('node:crypto').createHash;
    return {
        clean,
        remove: clean,
        normalizeUsername: value => clean(value).toLowerCase(),
        charclean: value => String(value ?? '').replace(/[^A-Za-z0-9 ]/g, ''),
        onlyDigits: value => String(value ?? '').replace(/\D/g, ''),
        generateGJP2: password => sha1('sha1').update(String(password) + 'mI29fmAnxgTs').digest('hex'),
        genSolo3: password => sha1('sha1').update(String(password) + 'oC36fpYaPtdg').digest('hex'),
        genSolo4: password => sha1('sha1').update(String(password) + 'pC26fpYaQCtg').digest('hex')
    };
}

function makeDatabase() {
    try {
        const Database = require('better-sqlite3');
        db = new Database(process.env.GDPS_DATABASE_PATH || 'gd_server.db');
    } catch (error) {
        process.stderr.write(`External JavaScript plugins cannot use SQLite: ${error.message}\n`);
        db = null;
    }
    if (!db) {
        const unavailable = () => { throw new Error('SQLite adapter is unavailable in the JavaScript plugin bridge'); };
        return {
            prepare: unavailable, exec: unavailable, pragma: unavailable,
            transaction: unavailable, close() {}
        };
    }
    return db;
}

async function loadPlugins(directory, enabled, runtimeConfig) {
    config = runtimeConfig || {};
    const app = makeApp();
    app.locals = { config };
    const database = makeDatabase();
    const api = {
        app,
        db: database,
        config,
        utils: pluginUtils(),
        hooks,
        registerHook: hooks.register.bind(hooks),
        on: hooks.on.bind(hooks),
        once: hooks.once.bind(hooks),
        trigger: hooks.trigger.bind(hooks),
        triggerAsync: hooks.triggerAsync.bind(hooks),
        use: hooks.use.bind(hooks),
        addEndpoint: hooks.addEndpoint.bind(hooks),
        addDashboardRoute: hooks.addDashboardRoute.bind(hooks),
        getApp: () => app,
        getPlugin: name => hooks.plugins.get(name) || null,
        listPlugins: () => [...hooks.plugins.values()]
    };

    if (enabled) {
        const root = path.resolve(directory || 'plugins');
        let candidates = [];
        try {
            for (const entry of fs.readdirSync(root, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
                if (entry.isDirectory()) {
                    const nested = path.join(root, entry.name, 'index.js');
                    if (fs.existsSync(nested)) candidates.push(nested);
                } else if (entry.isFile() && entry.name.endsWith('.js')) {
                    candidates.push(path.join(root, entry.name));
                }
            }
        } catch (error) {
            if (error.code !== 'ENOENT') process.stderr.write(`Plugin directory unavailable: ${error.message}\n`);
        }

        for (const filename of candidates) {
            try {
                const exported = require(filename);
                const plugin = typeof exported === 'function'
                    ? { name: exported.name || path.basename(filename), install: exported }
                    : exported;
                const install = plugin?.install || plugin?.register || plugin?.setup || plugin?.default;
                if (typeof install !== 'function') throw new TypeError('Plugin must export an installer');
                await install(api, { app, config, db: database, utils: api.utils }, hooks);
                const name = plugin.name || plugin.id || path.basename(filename);
                hooks.plugins.set(name, { name, metadata: plugin.metadata || {}, registeredAt: Date.now() });
            } catch (error) {
                process.stderr.write(`Failed to load plugin ${filename}: ${error.message || error}\n`);
            }
        }
    }
    loaded = true;
    return { count: hooks.plugins.size, routes: routes.map(route => ({
        method: route.method.toLowerCase(), path: route.path, dashboard: route.dashboard
    })) };
}

function matchRoute(pattern, target) {
    const expected = pattern.split('/').filter(Boolean);
    const actual = target.split('?')[0].split('/').filter(Boolean);
    if (expected.length !== actual.length) return null;
    const params = {};
    for (let i = 0; i < expected.length; i++) {
        if (expected[i].startsWith(':')) params[expected[i].slice(1)] = decodeURIComponent(actual[i]);
        else if (expected[i] !== actual[i]) return null;
    }
    return params;
}

function makeResponse() {
    const response = { statusCode: 200, headers: {}, body: '', ended: false };
    response.status = code => (response.statusCode = code, response);
    response.type = type => (response.headers['content-type'] = type, response);
    response.setHeader = (name, value) => { response.headers[String(name).toLowerCase()] = value; };
    response.getHeader = name => response.headers[String(name).toLowerCase()];
    response.hasHeader = name => String(name).toLowerCase() in response.headers;
    response.send = value => {
        response.body = Buffer.isBuffer(value) ? value.toString('base64') : String(value ?? '');
        response.ended = true;
        return response;
    };
    response.json = value => {
        response.headers['content-type'] = 'application/json';
        response.body = JSON.stringify(value);
        response.ended = true;
        return response;
    };
    response.end = value => {
        if (value !== undefined) response.body = Buffer.isBuffer(value) ? value.toString('base64') : String(value);
        response.ended = true;
        return response;
    };
    response.redirect = (statusOrUrl, maybeUrl) => {
        response.statusCode = maybeUrl === undefined ? 302 : statusOrUrl;
        response.headers.location = maybeUrl === undefined ? statusOrUrl : maybeUrl;
        response.ended = true;
        return response;
    };
    Object.defineProperty(response, 'writableEnded', { get: () => response.ended });
    Object.defineProperty(response, 'headersSent', { get: () => response.ended });
    return response;
}

function runMiddleware(stack, req, res, handler) {
    return new Promise((resolve, reject) => {
        let index = 0;
        const next = error => {
            if (error) return reject(error);
            if (res.ended) return resolve();
            const callback = stack[index++];
            if (!callback) {
                try { Promise.resolve(handler(req, res, next)).then(resolve, reject); }
                catch (failure) { reject(failure); }
                return;
            }
            try { Promise.resolve(callback(req, res, next)).catch(reject); }
            catch (failure) { reject(failure); }
        };
        next();
    });
}

async function dispatch(message) {
    const method = String(message.method || 'GET').toUpperCase();
    const target = message.path || '/';
    const request = message.request || {};
    const route = routes.find(candidate => (candidate.method === method || candidate.method === 'ALL') &&
        matchRoute(candidate.path, target));
    if (!route) return { matched: false };
    const params = matchRoute(route.path, target);
    const url = new URL(target + (request.queryString ? `?${request.queryString}` : ''), 'http://localhost');
    const req = Object.assign({}, request, {
        method,
        url: url.pathname + url.search,
        originalUrl: url.pathname + url.search,
        path: url.pathname,
        params,
        query: request.query || Object.fromEntries(url.searchParams.entries()),
        headers: request.headers || {},
        body: request.body || {},
        app: { locals: { config } },
        get(name) { return this.headers[String(name).toLowerCase()]; },
        is(type) { return String(this.headers['content-type'] || '').split(';')[0].toLowerCase() === String(type).toLowerCase(); }
    });
    Object.defineProperty(req, 'ip', { get: () => request.ip || '' });
    const res = makeResponse();
    try {
        await runMiddleware([...middlewares, ...route.middleware], req, res, route.handler);
    } catch (error) {
        return { matched: true, statusCode: 500, headers: { 'content-type': 'text/plain' }, body: String(error.message || error) };
    }
    return res.ended
        ? { matched: true, statusCode: res.statusCode, headers: res.headers, body: res.body }
        : { matched: false };
}

async function processMessage(message) {
    if (message.op === 'load') {
        return await loadPlugins(message.pluginDirectory, message.pluginsEnabled !== false, message.config);
    }
    if (message.op === 'dispatch') return dispatch(message);
    if (message.op === 'hook') {
        const payload = message.payload || {};
        payload.config = config;
        hooks.trigger(message.name, payload);
        return { triggered: true };
    }
    if (message.op === 'shutdown') {
        if (db && db.open) db.close();
        return { stopped: true, exit: true };
    }
    return { error: 'unknown operation' };
}

const input = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
input.on('line', async line => {
    let response;
    let exit = false;
    try {
        const message = JSON.parse(line);
        response = await processMessage(message);
        exit = message.op === 'shutdown';
    } catch (error) {
        response = { error: error.message || String(error) };
    }
    process.stdout.write(JSON.stringify(response || {}) + '\n');
    if (exit) process.exit(0);
});
