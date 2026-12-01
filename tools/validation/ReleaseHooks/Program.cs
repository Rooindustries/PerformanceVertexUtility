using System.Reflection;
using System.Reflection.Metadata;
using System.Reflection.PortableExecutable;
using System.Runtime.Loader;

string[] hookMembers = ["TestStorage", "FixturePoints", "TweakFixturePath", "FixtureRestoreStore"];
var failures = 0;
void Check(bool condition, string name)
{
    if (!condition) failures++;
    Console.WriteLine((condition ? "PASS " : "FAIL ") + name);
}
foreach (var path in args.Select(Path.GetFullPath))
{
    using (var stream = File.OpenRead(path))
    using (var reader = new PEReader(stream))
    {
        var metadata = reader.GetMetadataReader();
        var names = metadata.TypeDefinitions.Select(type => metadata.GetString(metadata.GetTypeDefinition(type).Name))
            .Concat(metadata.MethodDefinitions.Select(method => metadata.GetString(metadata.GetMethodDefinition(method).Name)))
            .Concat(metadata.PropertyDefinitions.Select(property => metadata.GetString(metadata.GetPropertyDefinition(property).Name)))
            .Concat(metadata.FieldDefinitions.Select(field => metadata.GetString(metadata.GetFieldDefinition(field).Name))).ToArray();
        var found = hookMembers.Where(hook => names.Any(name => name.Contains(hook, StringComparison.Ordinal))).ToArray();
        Check(found.Length == 0, path + " carries no test-hook member" + (found.Length == 0 ? "" : ": " + string.Join(", ", found)));
    }
    if (!string.Equals(Path.GetFileName(path), "Optimizer.Host.dll", StringComparison.OrdinalIgnoreCase)) continue;
    var context = new AssemblyLoadContext("release-host-" + Guid.NewGuid().ToString("N"), true);
    context.Resolving += (loader, name) => Path.Combine(Path.GetDirectoryName(path)!, name.Name + ".dll") is var candidate && File.Exists(candidate)
        ? loader.LoadFromAssemblyPath(candidate) : null;
    try
    {
        var host = context.LoadFromAssemblyPath(path);
        var program = host.GetType("Program", true)!;
        var selector = program.GetMethods(BindingFlags.Static | BindingFlags.NonPublic | BindingFlags.Public)
            .Single(method => method.Name.Contains("RestoreStore", StringComparison.Ordinal) && !method.Name.Contains("Fixture", StringComparison.Ordinal));
        var requestType = host.GetType("HostRequest", true)!;
        object Request(string? fixture)
        {
            var request = Activator.CreateInstance(requestType, true)!;
            requestType.GetProperty("FixturePath")!.SetValue(request, fixture);
            return request;
        }
        var missing = Path.Combine(Path.GetTempPath(), "roo-industries-no-fixture-" + Guid.NewGuid().ToString("N") + ".json");
        Check(selector.Invoke(null, [Request(null)]) is null, path + " picks no fixture restore store for a plain request");
        Check(selector.Invoke(null, [Request(missing)]) is null, path + " picks no fixture restore store when a request names a fixture");
    }
    finally { context.Unload(); }
}
return failures == 0 ? 0 : 1;
