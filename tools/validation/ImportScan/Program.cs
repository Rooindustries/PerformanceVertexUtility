using System.Reflection;
using System.Reflection.Metadata;
using System.Reflection.PortableExecutable;
using System.Text.RegularExpressions;

var native = new Regex(@"^(?:MoveFile\w*|ReplaceFile\w*|SetFileInformationByHandle\w*|NtSetInformationFile|ZwSetInformationFile)$", RegexOptions.IgnoreCase);
var allowed = new Dictionary<string, string>
{
    ["RooIndustries.Optimizer.OperationFiles.SetFileInformationByHandle"] = "the handle rename of a save, inside the helper",
    ["RooIndustriesProcessGovernor.SetFileInformationByHandle"] = "the handle rename of a governor save, inside the helper",
    ["RooIndustries.Optimizer.NativeFiles.SetFileInformationByHandle"] = "delete marks and timestamps only, no rename",
    ["RooIndustries.Optimizer.FileLease.SetDispositionInformation"] = "delete marks only, no rename",
    ["RooIndustries.Optimizer.FileLease.SetBasicInformation"] = "timestamps only, no rename",
    ["RooIndustries.Optimizer.FileLease.SetRenameInformation"] = "renames onto a fresh sibling name, never over a file",
};
var every = args.FirstOrDefault() == "--every";
var used = new HashSet<string>();
var failures = new List<string>();
foreach (var path in args.Where(argument => argument != "--every"))
{
    using var pe = new PEReader(File.OpenRead(path));
    var metadata = pe.GetMetadataReader();
    foreach (var handle in metadata.MethodDefinitions)
    {
        var method = metadata.GetMethodDefinition(handle);
        if ((method.Attributes & MethodAttributes.PinvokeImpl) == 0) continue;
        var entry = metadata.GetString(method.GetImport().Name);
        if (!native.IsMatch(entry)) continue;
        var name = TypeName(metadata, method.GetDeclaringType()) + "." + metadata.GetString(method.Name);
        if (allowed.ContainsKey(name)) used.Add(name);
        else failures.Add($"{path}: {name} imports {entry} outside RooIndustriesFileReplace");
    }
}
if (every) failures.AddRange(allowed.Keys.Except(used).Select(name => $"{name} no longer imports a file rename, so its exemption must go"));
failures.ForEach(Console.WriteLine);
Console.WriteLine($"Native imports: {args.Length - (every ? 1 : 0)} assemblies read, {failures.Count} failures");
return failures.Count == 0 ? 0 : 1;

static string TypeName(MetadataReader metadata, TypeDefinitionHandle handle)
{
    var type = metadata.GetTypeDefinition(handle);
    var name = metadata.GetString(type.Name);
    if (!type.GetDeclaringType().IsNil) return TypeName(metadata, type.GetDeclaringType()) + "+" + name;
    var space = metadata.GetString(type.Namespace);
    return space.Length == 0 ? name : space + "." + name;
}
