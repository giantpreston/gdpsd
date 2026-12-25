module secrets;

enum commonSecret = "Wmfd2893gb7";
enum accountSecret = "Wmfv3899gc9";
enum levelSecret = "Wmfv2898gc9";
enum modSecret = "Wmfp3879gc3";

bool validSecret(string supplied, string expected = commonSecret)
{
    if (supplied.length != expected.length) return false;
    uint difference;
    foreach (i, ch; supplied) difference |= ch ^ expected[i];
    return difference == 0;
}
