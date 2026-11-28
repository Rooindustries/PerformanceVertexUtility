using System.Text.Json.Nodes;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

var input = JsonNode.Parse(File.ReadAllText(args[0]))!;
var facts = new JsonArray();
Unit.SafeNames = [.. input["environment"]!.AsArray().Select(name => (string)name!)];
var units = input["units"]!.AsArray().Select(unit => new Unit(unit!, (string)input["root"]!, facts)).ToList();
foreach (var unit in units)
    unit.Read(units);
Unit.Spread(units);
foreach (var unit in units)
    unit.ScanAll();
Console.Out.Write(facts.ToJsonString());

sealed class Unit
{
    const string Hole = "\0";
    const string PathPiece = "\u0001";
    const string Self = "\u0002";
    static readonly SymbolDisplayFormat TypeFormat = new(
        typeQualificationStyle: SymbolDisplayTypeQualificationStyle.NameAndContainingTypesAndNamespaces,
        genericsOptions: SymbolDisplayGenericsOptions.None);

    readonly JsonNode unit;
    readonly string root;
    readonly JsonArray facts;
    CSharpCommandLineArguments parsed;
    readonly List<(CSharpCommandLineArguments Parsed, bool Framework)> variants;
    bool framework;
    readonly string dir;
    public readonly string? Output;
    CSharpCompilation? built;
    bool building;
    CSharpCompilation compilation = null!;
    readonly HashSet<IAssemblySymbol> repo = new(SymbolEqualityComparer.Default);
    readonly Dictionary<ISymbol, List<IOperation>> calls = new(SymbolEqualityComparer.Default);
    readonly HashSet<ISymbol> grouped = new(SymbolEqualityComparer.Default);

    public Unit(JsonNode unit, string root, JsonArray facts)
    {
        this.unit = unit;
        this.root = root;
        this.facts = facts;
        dir = (string)unit["dir"]!;
        var arguments = unit["args"]!.AsArray().Select(a => (string)a!).ToList();
        parsed = CSharpCommandLineParser.Default.Parse(arguments, dir, null);
        variants = [(parsed, false)];
        if (unit["framework"] is { } other)
            variants.Add((CSharpCommandLineParser.Default.Parse(other.AsArray().Select(a => (string)a!), dir, null), true));
        if (arguments.Any(a => a.StartsWith("/out:")) && parsed.OutputFileName is not null)
            Output = Path.GetFullPath(Path.Combine(parsed.OutputDirectory, parsed.OutputFileName));
    }

    CSharpCompilation Build(List<Unit> units)
    {
        if (built is not null)
            return built;
        if (building)
            throw new InvalidOperationException("Projects reference each other in a cycle: " + Output);
        building = true;
        var trees = parsed.SourceFiles.Select(source =>
        {
            using var stream = File.OpenRead(source.Path);
            return CSharpSyntaxTree.ParseText(SourceText.From(stream), parsed.ParseOptions, source.Path);
        }).ToList();
        var references = new List<MetadataReference>();
        if (framework)
        {
            var paths = typeof(Unit).Assembly.GetCustomAttributes(typeof(System.Reflection.AssemblyMetadataAttribute), false).Cast<System.Reflection.AssemblyMetadataAttribute>().ToDictionary(a => a.Key, a => a.Value!);
            references.AddRange(Directory.GetFiles(paths["framework"], "*.dll").Concat(Directory.GetFiles(Path.Combine(paths["framework"], "Facades"), "*.dll"))
                .Append(Path.Combine(paths["powershell"], "System.Management.Automation.dll")).Select(path => MetadataReference.CreateFromFile(path)));
        }
        foreach (var reference in framework ? [] : parsed.MetadataReferences)
        {
            var path = Path.GetFullPath(reference.Reference, dir);
            var producer = units.FirstOrDefault(u => u.Output is not null && u != this && Path.GetFileName(u.Output) == Path.GetFileName(path) && path.StartsWith(u.dir + Path.DirectorySeparatorChar));
            if (producer is null && !File.Exists(path))
                continue;
            references.Add(producer is not null ? producer.Build(units).ToMetadataReference(reference.Properties.Aliases) : MetadataReference.CreateFromFile(path, reference.Properties));
        }
        CSharpCompilation result = CSharpCompilation.Create(Output is null ? "reader" : Path.GetFileNameWithoutExtension(Output), trees, references, parsed.CompilationOptions);
        var markup = trees.SelectMany(tree => tree.GetRoot().DescendantNodes().OfType<Microsoft.CodeAnalysis.CSharp.Syntax.ClassDeclarationSyntax>()
                .Where(type => type.Modifiers.Any(m => m.Text == "partial") && File.Exists(Path.ChangeExtension(tree.FilePath, null))
                    && type.DescendantNodes().OfType<Microsoft.CodeAnalysis.CSharp.Syntax.InvocationExpressionSyntax>().Any(call => call.Expression.ToString() == "InitializeComponent"))
                .Select(type => result.GetSemanticModel(tree).GetDeclaredSymbol(type)))
            .OfType<INamedTypeSymbol>().Where(type => type.GetMembers("InitializeComponent").IsEmpty).ToList();
        if (markup.Count > 0)
            result = result.AddSyntaxTrees(markup.Select(type => CSharpSyntaxTree.ParseText(
                (type.ContainingNamespace.IsGlobalNamespace ? "" : "namespace " + type.ContainingNamespace.ToDisplayString() + ";") + " partial class " + type.Name + " { void InitializeComponent() { } "
                + Named(result, type.DeclaringSyntaxReferences.Select(r => Path.ChangeExtension(r.SyntaxTree.FilePath, null)).First(File.Exists)) + " }",
                parsed.ParseOptions, Path.Combine(dir, type.Name + ".markup.g.cs"))));
        var loader = new Loader();
        var generators = parsed.AnalyzerReferences.SelectMany(r => new Microsoft.CodeAnalysis.Diagnostics.AnalyzerFileReference(Path.GetFullPath(r.FilePath, dir), loader).GetGenerators(LanguageNames.CSharp)).ToList();
        if (generators.Count > 0)
        {
            var configs = AnalyzerConfigSet.Create(parsed.AnalyzerConfigPaths.Select(p => AnalyzerConfig.Parse(SourceText.From(File.ReadAllText(p)), p)).ToList());
            CSharpGeneratorDriver.Create(generators, parseOptions: parsed.ParseOptions, optionsProvider: new Options(configs))
                .RunGeneratorsAndUpdateCompilation(result, out var generated, out _);
            result = (CSharpCompilation)generated;
        }
        building = false;
        return built = result;
    }

    static string Named(CSharpCompilation compilation, string markup)
    {
        var xaml = System.Xml.Linq.XNamespace.Get("http://schemas.microsoft.com/winfx/2006/xaml");
        var presentation = new[] { "Microsoft.UI.Xaml.Controls", "Microsoft.UI.Xaml.Controls.Primitives", "Microsoft.UI.Xaml.Shapes", "Microsoft.UI.Xaml.Documents", "Microsoft.UI.Xaml.Media", "Microsoft.UI.Xaml.Media.Animation", "Microsoft.UI.Xaml.Media.Imaging", "Microsoft.UI.Xaml" };
        var fields = new Dictionary<string, string>();
        foreach (var element in System.Xml.Linq.XDocument.Load(markup).Descendants())
        {
            var name = (string?)element.Attribute(xaml + "Name") ?? (string?)element.Attribute("Name");
            var space = element.Name.NamespaceName;
            var spaces = space.StartsWith("using:") ? [space[6..]] : space.StartsWith("clr-namespace:") ? [space[14..].Split(';')[0]] : presentation;
            var type = spaces.Select(n => compilation.GetTypeByMetadataName(n + "." + element.Name.LocalName)).FirstOrDefault(t => t is not null);
            if (name is not null && type is not null)
                fields.TryAdd(name, "internal global::" + type.ToDisplayString() + " " + name + " = null!;");
        }
        return string.Join(" ", fields.Values);
    }

    public void Read(List<Unit> units)
    {
        var report = unit["report"]!.AsObject().ToDictionary(p => Path.GetFullPath(p.Key), p => ((string)p.Value!["file"]!, (int)p.Value!["offset"]!));
        if (report.Count == 0)
            return;
        compilation = Build(units);
        if (variants.Count > 1 && Errors(compilation, report) > 0)
        {
            var first = compilation;
            (parsed, framework, built) = (variants[1].Parsed, true, null);
            compilation = Build(units);
            if (Errors(compilation, report) >= Errors(first, report))
                (parsed, framework, built, compilation) = (variants[0].Parsed, false, first, first);
        }
        foreach (var reference in compilation.References)
            if (compilation.GetAssemblyOrModuleSymbol(reference) is IAssemblySymbol assembly && reference is CompilationReference)
                repo.Add(assembly);
        trees = compilation.SyntaxTrees.Where(t => parsed.SourceFiles.Any(s => s.Path == t.FilePath)).ToList();
        foreach (var tree in trees)
            Index(tree);
        this.report = report;
    }

    List<SyntaxTree> trees = [];
    Dictionary<string, (string, int)> report = [];
    static readonly HashSet<string> Launching = [];

    static string Qualified(IMethodSymbol method) => method.ContainingType.OriginalDefinition.ToDisplayString(TypeFormat) + "." + method.Name;

    public void ScanAll()
    {
        foreach (var tree in trees)
            if (report.TryGetValue(Path.GetFullPath(tree.FilePath), out var place))
                Scan(tree, place.Item1, place.Item2);
    }

    static int Errors(CSharpCompilation compilation, Dictionary<string, (string, int)> report) =>
        compilation.SyntaxTrees.Where(t => report.ContainsKey(Path.GetFullPath(t.FilePath)))
            .Sum(t => compilation.GetSemanticModel(t).GetDiagnostics().Count(d => d.Severity == DiagnosticSeverity.Error && !d.IsWarningAsError));

    IEnumerable<IOperation> Operations(SyntaxTree tree)
    {
        var model = compilation.GetSemanticModel(tree);
        foreach (var node in tree.GetRoot().DescendantNodesAndSelf())
            if (model.GetOperation(node) is { Parent: null } root and not IAttributeOperation)
                foreach (var operation in root.DescendantsAndSelf())
                    yield return operation;
    }

    void Index(SyntaxTree tree)
    {
        foreach (var operation in Operations(tree))
        {
            switch (operation)
            {
                case IInvocationOperation invocation:
                    Add(calls, invocation.TargetMethod.OriginalDefinition, operation);
                    if (IsStart(invocation.TargetMethod) && Encloser(invocation) is { } starter)
                        Launching.Add(Qualified(starter.OriginalDefinition));
                    break;
                case IObjectCreationOperation { Constructor: { } constructor }:
                    Add(calls, constructor.OriginalDefinition, operation);
                    break;
                case IMethodReferenceOperation reference:
                    grouped.Add(reference.Method.OriginalDefinition);
                    break;
            }
        }
    }

    static void Add<TKey>(Dictionary<TKey, List<IOperation>> map, TKey key, IOperation value) where TKey : notnull
    {
        if (!map.TryGetValue(key, out var list))
            map[key] = list = [];
        list.Add(value);
    }

    void Scan(SyntaxTree tree, string file, int offset)
    {
        var model = compilation.GetSemanticModel(tree);
        foreach (var declaration in tree.GetRoot().DescendantNodes().OfType<Microsoft.CodeAnalysis.CSharp.Syntax.BaseTypeDeclarationSyntax>())
            if (model.GetDeclaredSymbol(declaration) is INamedTypeSymbol declared)
            {
                var nested = declared.Name;
                for (var outer = declared.ContainingType; outer is not null; outer = outer.ContainingType)
                    nested = outer.Name + "+" + nested;
                var space = declared.ContainingNamespace.IsGlobalNamespace ? "" : declared.ContainingNamespace.ToDisplayString() + ".";
                Emit(file, 1, "type", space + nested);
                Emit(file, 1, "type", declared.ToDisplayString(TypeFormat));
            }
        int Line(SyntaxNode node) => tree.GetLineSpan(node.Span).StartLinePosition.Line + 1 + offset;
        foreach (var error in model.GetDiagnostics().Where(d => d.Severity == DiagnosticSeverity.Error && !d.IsWarningAsError && d.Location.IsInSource))
            Emit(file, error.Location.GetLineSpan().StartLinePosition.Line + 1 + offset, "unreadable", "the compiler cannot read this: " + error.GetMessage());
        foreach (var operation in Operations(tree))
        {
            var line = Line(operation.Syntax);
            switch (operation)
            {
                case IInvocationOperation invocation when IsStart(invocation.TargetMethod):
                    Launch(file, line, invocation);
                    break;
                case IInvocationOperation invocation:
                    Reach(file, line, invocation, invocation.TargetMethod, invocation.Arguments);
                    Use(file, line, invocation.TargetMethod, Keyed(invocation, Arguments(invocation.Arguments)));
                    break;
                case IObjectCreationOperation { Constructor: { } constructor } creation:
                    Reach(file, line, creation, constructor, creation.Arguments);
                    Use(file, line, constructor, Arguments(creation.Arguments));
                    break;
                case IMethodReferenceOperation reference:
                    Reach(file, line, reference, reference.Method, []);
                    Use(file, line, reference.Method, new JsonArray(reference.Method.Parameters.Select(p => (JsonNode?)new JsonObject { ["i"] = p.Ordinal, ["name"] = p.Name, ["type"] = p.Type.ToDisplayString(TypeFormat) }).ToArray()));
                    break;
                case IPropertyReferenceOperation property:
                    var write = operation.Parent is IAssignmentOperation assignment && assignment.Target == operation ? assignment : null;
                    var accessor = write is null ? property.Property.GetMethod : property.Property.SetMethod;
                    if (accessor is not null)
                        Use(file, line, accessor, write is ISimpleAssignmentOperation simple ? [Argument(0, "value", simple.Value)] : write is null ? [] : null);
                    break;
                case IEventReferenceOperation subscription when subscription.Event.AddMethod is { } add:
                    Use(file, line, add, null);
                    break;
                case IDynamicInvocationOperation or IDynamicMemberReferenceOperation or IDynamicObjectCreationOperation or IDynamicIndexerAccessOperation:
                    Emit(file, line, "unreadable", "a dynamic call names no member the check can classify");
                    break;
                case IFunctionPointerInvocationOperation:
                    Emit(file, line, "unreadable", "a function pointer call names no member the check can classify");
                    break;
                case IConversionOperation { OperatorMethod: { } method }:
                    Use(file, line, method, null);
                    break;
                case IUnaryOperation { OperatorMethod: { } method }:
                    Use(file, line, method, null);
                    break;
                case IBinaryOperation { OperatorMethod: { } method }:
                    Use(file, line, method, null);
                    break;
                case ICompoundAssignmentOperation { OperatorMethod: { } method }:
                    Use(file, line, method, null);
                    break;
                case IIncrementOrDecrementOperation { OperatorMethod: { } method }:
                    Use(file, line, method, null);
                    break;
                case IForEachLoopOperation when operation.Syntax is Microsoft.CodeAnalysis.CSharp.Syntax.CommonForEachStatementSyntax loop:
                    var each = model.GetForEachStatementInfo(loop);
                    foreach (var method in new[] { each.GetEnumeratorMethod, each.MoveNextMethod, each.CurrentProperty?.GetMethod, each.DisposeMethod }.OfType<IMethodSymbol>())
                        Use(file, line, method, null);
                    break;
                case IAwaitOperation when operation.Syntax is Microsoft.CodeAnalysis.CSharp.Syntax.AwaitExpressionSyntax awaited:
                    var wait = model.GetAwaitExpressionInfo(awaited);
                    foreach (var method in new[] { wait.GetAwaiterMethod, wait.GetResultMethod, wait.IsCompletedProperty?.GetMethod }.OfType<IMethodSymbol>())
                        Use(file, line, method, null);
                    break;
                case IUsingOperation { Resources: var held }:
                    Dispose(file, line, held);
                    break;
                case IUsingDeclarationOperation { DeclarationGroup: var held }:
                    Dispose(file, line, held);
                    break;
                case IDeconstructionAssignmentOperation when operation.Syntax is Microsoft.CodeAnalysis.CSharp.Syntax.AssignmentExpressionSyntax split && model.GetDeconstructionInfo(split).Method is { } method:
                    Use(file, line, method, null);
                    break;
                case IRecursivePatternOperation { DeconstructSymbol: IMethodSymbol method }:
                    Use(file, line, method, null);
                    break;
                case IImplicitIndexerReferenceOperation reference:
                    foreach (var method in new[] { (reference.LengthSymbol as IPropertySymbol)?.GetMethod, reference.IndexerSymbol as IMethodSymbol, (reference.IndexerSymbol as IPropertySymbol)?.GetMethod }.OfType<IMethodSymbol>())
                        Use(file, line, method, null);
                    break;
                case ICollectionExpressionOperation { ConstructMethod: { } method }:
                    Use(file, line, method, null);
                    break;
            }
            if (!Understood.Contains(operation.Kind) && !(operation.Kind == OperationKind.None && operation.Parent is INameOfOperation))
                Emit(file, line, "unreadable", "the check has no rule for the C# operation " + operation.Kind);
        }
    }

    void Dispose(string file, int line, IOperation held)
    {
        foreach (var type in held.DescendantsAndSelf().Select(o => o switch { IVariableDeclaratorOperation d => d.Symbol.Type, IVariableDeclarationGroupOperation => null, IVariableDeclarationOperation => null, _ => o.Parent is IUsingOperation ? o.Type : null }).OfType<ITypeSymbol>())
            if (type.AllInterfaces.Concat([type]).SelectMany(i => i.GetMembers("Dispose")).OfType<IMethodSymbol>().FirstOrDefault(m => m.Parameters.Length == 0) is { } method)
                Use(file, line, type.TypeKind == TypeKind.Interface || method.ContainingType.TypeKind != TypeKind.Interface ? method : type.FindImplementationForInterfaceMember(method) as IMethodSymbol ?? method, null);
    }

    static readonly HashSet<OperationKind> Understood = [OperationKind.Block, OperationKind.VariableDeclarationGroup, OperationKind.Switch, OperationKind.Loop, OperationKind.Labeled, OperationKind.Branch,
        OperationKind.Empty, OperationKind.Return, OperationKind.YieldBreak, OperationKind.Lock, OperationKind.Try, OperationKind.Using, OperationKind.YieldReturn, OperationKind.ExpressionStatement,
        OperationKind.LocalFunction, OperationKind.RaiseEvent, OperationKind.Literal, OperationKind.Conversion, OperationKind.Invocation, OperationKind.ArrayElementReference, OperationKind.LocalReference,
        OperationKind.ParameterReference, OperationKind.FieldReference, OperationKind.MethodReference, OperationKind.PropertyReference, OperationKind.EventReference, OperationKind.Unary, OperationKind.Binary,
        OperationKind.Conditional, OperationKind.Coalesce, OperationKind.AnonymousFunction, OperationKind.ObjectCreation, OperationKind.ArrayCreation, OperationKind.InstanceReference, OperationKind.IsType,
        OperationKind.Await, OperationKind.SimpleAssignment, OperationKind.CompoundAssignment, OperationKind.EventAssignment, OperationKind.ConditionalAccess, OperationKind.ConditionalAccessInstance,
        OperationKind.InterpolatedString, OperationKind.AnonymousObjectCreation, OperationKind.ObjectOrCollectionInitializer, OperationKind.MemberInitializer, OperationKind.NameOf, OperationKind.Tuple,
        OperationKind.DynamicObjectCreation, OperationKind.DynamicMemberReference, OperationKind.DynamicInvocation, OperationKind.DynamicIndexerAccess, OperationKind.TranslatedQuery, OperationKind.DelegateCreation,
        OperationKind.DefaultValue, OperationKind.TypeOf, OperationKind.SizeOf, OperationKind.AddressOf, OperationKind.IsPattern, OperationKind.Increment, OperationKind.Throw, OperationKind.Decrement,
        OperationKind.DeconstructionAssignment, OperationKind.DeclarationExpression, OperationKind.OmittedArgument, OperationKind.FieldInitializer, OperationKind.VariableInitializer, OperationKind.PropertyInitializer,
        OperationKind.ParameterInitializer, OperationKind.ArrayInitializer, OperationKind.VariableDeclarator, OperationKind.VariableDeclaration, OperationKind.Argument, OperationKind.CatchClause,
        OperationKind.SwitchCase, OperationKind.CaseClause, OperationKind.InterpolatedStringText, OperationKind.Interpolation, OperationKind.ConstantPattern, OperationKind.DeclarationPattern,
        OperationKind.TupleBinary, OperationKind.MethodBody, OperationKind.ConstructorBody, OperationKind.Discard, OperationKind.CoalesceAssignment, OperationKind.Range, OperationKind.RecursivePattern,
        OperationKind.DiscardPattern, OperationKind.SwitchExpression, OperationKind.SwitchExpressionArm, OperationKind.PropertySubpattern, OperationKind.UsingDeclaration, OperationKind.NegatedPattern,
        OperationKind.BinaryPattern, OperationKind.TypePattern, OperationKind.RelationalPattern, OperationKind.With, OperationKind.InterpolatedStringHandlerCreation, OperationKind.InterpolatedStringAddition,
        OperationKind.InterpolatedStringAppendLiteral, OperationKind.InterpolatedStringAppendFormatted, OperationKind.InterpolatedStringAppendInvalid, OperationKind.InterpolatedStringHandlerArgumentPlaceholder,
        OperationKind.FunctionPointerInvocation, OperationKind.ListPattern, OperationKind.SlicePattern, OperationKind.ImplicitIndexerReference, OperationKind.Utf8String, OperationKind.Attribute,
        OperationKind.InlineArrayAccess, OperationKind.CollectionExpression, OperationKind.Spread];

    static bool IsStart(IMethodSymbol method) =>
        method.Name == "Start" && method.ContainingType.ToDisplayString(TypeFormat) == "System.Diagnostics.Process";

    void Use(string file, int line, IMethodSymbol method, JsonArray? arguments)
    {
        method = method.ReducedFrom ?? method;
        var type = method.ContainingType;
        if (method.GetDllImportData() is { } import)
        {
            Emit(file, line, "native", Native(import.ModuleName, import.EntryPointName ?? method.Name), arguments);
            return;
        }
        if (method.GetAttributes().FirstOrDefault(a => a.AttributeClass?.Name == "LibraryImportAttribute") is { } library)
        {
            var entry = library.NamedArguments.FirstOrDefault(a => a.Key == "EntryPoint").Value.Value as string;
            Emit(file, line, "native", Native(library.ConstructorArguments[0].Value as string, entry ?? method.Name), arguments);
            return;
        }
        if (type is not null && type.GetAttributes().Any(a => a.AttributeClass?.Name == "ComImportAttribute"))
        {
            Emit(file, line, "call", "com:" + type.ToDisplayString(TypeFormat) + "." + method.Name, arguments);
            return;
        }
        if (method.IsExtern)
        {
            Emit(file, line, "unreadable", "an extern method without an import names no library the check can classify");
            return;
        }
        if (type is null || SymbolEqualityComparer.Default.Equals(method.ContainingAssembly, compilation.Assembly) || repo.Contains(method.ContainingAssembly))
            return;
        Emit(file, line, "call", type.OriginalDefinition.ToDisplayString(TypeFormat) + "." + method.Name, arguments);
    }

    static string Native(string? module, string entry)
    {
        var name = Path.GetFileName(module ?? "").ToLowerInvariant();
        if (name.EndsWith(".dll"))
            name = name[..^4];
        return name + "!" + entry;
    }

    JsonArray Arguments(IEnumerable<IArgumentOperation> arguments) =>
        new(arguments.Where(a => a.Parameter is not null).OrderBy(a => a.Parameter!.Ordinal).Select(a => (JsonNode?)Argument(a.Parameter!.Ordinal, a.Parameter.Name, a.Value)).ToArray());

    JsonObject Argument(int ordinal, string name, IOperation value)
    {
        var argument = new JsonObject { ["i"] = ordinal, ["name"] = name, ["type"] = value.Type?.ToDisplayString(TypeFormat) };
        if (Strip(value) is IObjectCreationOperation)
            argument["created"] = true;
        if (value is IConversionOperation { IsImplicit: true } conversion && conversion.Operand.ConstantValue.HasValue)
            value = conversion.Operand;
        if (value.ConstantValue is { HasValue: true, Value: var constant })
        {
            var named = value.Type is INamedTypeSymbol { TypeKind: TypeKind.Enum } enumeration
                ? enumeration.GetMembers().OfType<IFieldSymbol>().FirstOrDefault(f => f.HasConstantValue && Equals(f.ConstantValue, constant))?.Name
                : null;
            argument["value"] = named is not null ? JsonValue.Create(named) : constant switch
            {
                null => null,
                string text => JsonValue.Create(text),
                bool flag => JsonValue.Create(flag),
                char letter => JsonValue.Create(letter.ToString()),
                double or float => JsonValue.Create(Convert.ToDouble(constant).ToString("R")),
                _ => JsonValue.Create(Convert.ToDecimal(constant)),
            };
        }
        return argument;
    }

    void Emit(string file, int line, string kind, string name, JsonArray? arguments = null, JsonObject? extra = null)
    {
        var fact = new JsonObject { ["file"] = file, ["line"] = line, ["kind"] = kind, ["name"] = name, ["args"] = arguments };
        foreach (var pair in extra ?? [])
            fact[pair.Key] = pair.Value?.DeepClone();
        facts.Add(fact);
    }

    static JsonObject Within(IMethodSymbol method, bool from) => new() { ["within"] = Qualified(method.OriginalDefinition), ["fromParameter"] = from };

    static IMethodSymbol? Encloser(IOperation operation)
    {
        var symbol = operation.SemanticModel?.GetEnclosingSymbol(operation.Syntax.SpanStart);
        while (symbol is IMethodSymbol { MethodKind: MethodKind.AnonymousFunction } lambda)
            symbol = lambda.ContainingSymbol;
        return symbol as IMethodSymbol;
    }

    public static void Spread(List<Unit> units)
    {
        for (var grown = true; grown;)
        {
            grown = false;
            foreach (var unit in units)
                foreach (var (target, sites) in unit.calls)
                    if (target is IMethodSymbol method && Launching.Contains(Qualified(method)))
                        foreach (var site in sites)
                            if (Encloser(site) is { } caller && Launching.Add(Qualified(caller.OriginalDefinition)))
                                grown = true;
        }
    }

    void Reach(string file, int line, IOperation operation, IMethodSymbol target, IEnumerable<IArgumentOperation> arguments)
    {
        if ((SymbolEqualityComparer.Default.Equals(target.ContainingAssembly, compilation.Assembly) || repo.Contains(target.ContainingAssembly))
            && Launching.Contains(Qualified(target.OriginalDefinition)) && Encloser(operation) is { } caller)
            Emit(file, line, "call", "repo:" + Qualified(target.OriginalDefinition), null, Within(caller, arguments.Any(a => Varied(a.Value))));
    }

    static readonly string[] Settings = ["FileName", "Arguments", "ArgumentList", "UseShellExecute", "CreateNoWindow", "RedirectStandardOutput", "RedirectStandardError", "RedirectStandardInput",
        "StandardOutputEncoding", "StandardErrorEncoding", "WorkingDirectory", "WindowStyle", "Environment", "EnvironmentVariables"];

    static IOperation Strip(IOperation operation)
    {
        while (operation is IConversionOperation conversion)
            operation = conversion.Operand;
        return operation;
    }

    static bool Varied(IOperation? operation) => operation is not null && operation.DescendantsAndSelf().Any(o => o is IParameterReferenceOperation or ILocalReferenceOperation);

    JsonArray Keyed(IInvocationOperation invocation, JsonArray arguments)
    {
        var hive = invocation.Instance is IFieldReferenceOperation or IPropertyReferenceOperation && Strip(invocation.Instance) is IMemberReferenceOperation { Member: var member }
            && member.ContainingType.ToDisplayString(TypeFormat) == "Microsoft.Win32.Registry" && member.IsStatic ? member.Name : null;
        var root = hive switch { "CurrentUser" => "HKEY_CURRENT_USER", "LocalMachine" => "HKEY_LOCAL_MACHINE", "ClassesRoot" => "HKEY_CLASSES_ROOT", "Users" => "HKEY_USERS", "CurrentConfig" => "HKEY_CURRENT_CONFIG", _ => null };
        if (root is not null && invocation.Arguments.FirstOrDefault(a => a.Parameter?.Ordinal == 0)?.Value.ConstantValue is { HasValue: true, Value: string subkey })
            arguments.Add(new JsonObject { ["name"] = "key", ["value"] = root + "\\" + subkey });
        return arguments;
    }

    void Launch(string file, int line, IInvocationOperation invocation)
    {
        IOperation? program = null, arguments = null;
        var list = new List<IOperation>();
        var why = invocation.Instance is not null ? "the program this starts comes from start settings made elsewhere, which the check does not follow" : null;
        if (why is null && invocation.Arguments.FirstOrDefault() is { Value.Type.Name: "ProcessStartInfo" } info)
        {
            if (Strip(info.Value) is not IObjectCreationOperation creation)
                why = "the program this starts comes from start settings made elsewhere, which the check does not follow";
            else
            {
                program = Argument(creation.Arguments, "fileName");
                arguments = Argument(creation.Arguments, "arguments");
                foreach (var setting in creation.Initializer?.Initializers ?? [])
                {
                    var (name, value) = setting switch
                    {
                        ISimpleAssignmentOperation { Target: IPropertyReferenceOperation target } assigned => (target.Property.Name, (IOperation?)assigned.Value),
                        IMemberInitializerOperation { InitializedMember: IPropertyReferenceOperation target } nested => (target.Property.Name, nested.Initializer),
                        _ => ("", null),
                    };
                    if (!Settings.Contains(name))
                        why = "these start settings set something the check has no rule for";
                    else if (name == "FileName")
                        program = value;
                    else if (name == "Arguments")
                        arguments = value;
                    else if (name == "ArgumentList" && value is IObjectOrCollectionInitializerOperation items)
                        list.AddRange(items.Initializers.OfType<IInvocationOperation>().Select(add => add.Arguments[0].Value));
                    else if (name is "Environment" or "EnvironmentVariables" && value is IObjectOrCollectionInitializerOperation pairs)
                        foreach (var pair in pairs.Initializers)
                            if ((pair is IInvocationOperation { Arguments: [var key, ..] } ? key.Value : pair is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Arguments: [var index] } } ? index.Value : null)?.ConstantValue
                                is not { HasValue: true, Value: string named } || !SafeNames.Contains(named))
                                why = "this starts a program with an environment variable that is not on the safe list of names";
                }
            }
        }
        else if (why is null)
        {
            program = Argument(invocation.Arguments, "fileName");
            arguments = Argument(invocation.Arguments, "arguments");
        }
        if (arguments is not null && arguments.Type?.SpecialType != SpecialType.System_String)
        {
            list.AddRange(Elements(arguments));
            arguments = null;
        }
        var given = invocation.Arguments.Select(a => a.Value).Append(invocation.Instance).ToList();
        var context = Encloser(invocation) is { } method ? Within(method, why is not null ? given.Any(Varied) : Varied(program) || Varied(arguments) || list.Any(Varied)) : new JsonObject();
        if (context.ContainsKey("within"))
            context["programFromParameter"] = why is not null ? given.Any(Varied) : Varied(program);
        if (why is not null)
        {
            Emit(file, line, "unreadable", why, null, context);
            return;
        }
        Command(file, line, program is null ? [Hole] : Single(program), arguments is null ? null : Single(arguments), list.Select(Single).ToList(), context);
    }

    public static HashSet<string> SafeNames = [];

    List<string> Single(IOperation operation) => Resolve(operation) is { Count: 1 } single ? single[0] : [Hole];

    static IOperation? Argument(IEnumerable<IArgumentOperation> arguments, string name) =>
        arguments.FirstOrDefault(a => a.Parameter?.Name == name && a.ArgumentKind != ArgumentKind.DefaultValue)?.Value;

    static IEnumerable<IOperation> Elements(IOperation operation)
    {
        operation = Strip(operation);
        return operation switch
        {
            IArrayCreationOperation { Initializer: { } initializer } => initializer.ElementValues,
            ICollectionExpressionOperation collection => collection.Elements,
            _ => [operation],
        };
    }

    List<List<string>> Resolve(IOperation? operation, int depth = 0)
    {
        if (operation is null || depth > 12)
            return [[Hole]];
        if (operation.ConstantValue is { HasValue: true } constant)
            return [[constant.Value as string ?? Hole]];
        switch (operation)
        {
            case IConversionOperation conversion:
                return Resolve(conversion.Operand, depth + 1);
            case IInterpolatedStringOperation interpolated:
                return interpolated.Parts.Aggregate(new List<List<string>> { new() }, (sum, part) => Concat(sum, part switch
                {
                    IInterpolatedStringTextOperation text => Resolve(text.Text, depth + 1),
                    IInterpolationOperation { Alignment: null, FormatString: null } hole => Resolve(hole.Expression, depth + 1),
                    _ => [[Hole]],
                }));
            case IBinaryOperation { OperatorKind: BinaryOperatorKind.Add } add when add.Type?.SpecialType == SpecialType.System_String:
                return Concat(Resolve(add.LeftOperand, depth + 1), Resolve(add.RightOperand, depth + 1));
            case IConditionalOperation { WhenFalse: { } otherwise } conditional:
                return Union(Resolve(conditional.WhenTrue, depth + 1), Resolve(otherwise, depth + 1));
            case IInvocationOperation call when call.TargetMethod.ContainingType.ToDisplayString(TypeFormat) == "System.IO.Path"
                    && call.TargetMethod.Name is "Combine" or "Join":
                var parts = call.Arguments.SelectMany(a => a.ArgumentKind == ArgumentKind.ParamArray ? Elements(a.Value) : [a.Value]).ToList();
                var joined = new List<List<string>> { new() };
                foreach (var (part, index) in parts.Select((p, i) => (p, i)))
                    joined = Concat(joined, index == 0 ? PathOf(Resolve(part, depth + 1)) : Concat([[@"\"]], PathOf(Resolve(part, depth + 1))));
                return joined;
            case IInvocationOperation call when call.TargetMethod.ContainingType.ToDisplayString(TypeFormat) == "System.IO.Path"
                    && call.TargetMethod.Name is "GetTempPath" or "GetDirectoryName" or "GetFullPath":
                return call.TargetMethod.Name == "GetFullPath" ? PathOf(Resolve(call.Arguments[0].Value, depth + 1)) : [[PathPiece]];
            case IInvocationOperation call when call.TargetMethod.ToDisplayString() == "System.Environment.GetFolderPath(System.Environment.SpecialFolder)":
                return [[PathPiece]];
            case IPropertyReferenceOperation property when property.Property.ContainingType.ToDisplayString(TypeFormat) + "." + property.Property.Name
                    is "System.Environment.SystemDirectory" or "System.AppContext.BaseDirectory":
                return [[PathPiece]];
            case IPropertyReferenceOperation { Property.Name: "ProcessPath" } property when property.Property.ContainingType.ToDisplayString(TypeFormat) == "System.Environment":
                return [[Self]];
            case IPropertyReferenceOperation { Property.Name: "Location", Instance: IInvocationOperation { TargetMethod.Name: "GetEntryAssembly" or "GetExecutingAssembly" } }:
                return [[Self]];
        }
        return [[Hole]];
    }

    static List<List<string>> PathOf(List<List<string>> values) =>
        values.Select(v => v.Select(piece => piece == Hole ? PathPiece : piece).ToList()).ToList();

    static List<List<string>> Union(List<List<string>> left, List<List<string>> right) =>
        left.Count + right.Count > 16 ? [[Hole]] : [.. left, .. right];

    static List<List<string>> Concat(List<List<string>> left, List<List<string>> right)
    {
        if (left.Count * right.Count > 16)
            return [[Hole]];
        return left.SelectMany(l => right.Select(r => Merge(l, r))).ToList();
    }

    static List<string> Merge(List<string> left, List<string> right)
    {
        var merged = new List<string>(left);
        foreach (var piece in right)
        {
            if (merged.Count > 0 && piece.Length > 0 && !IsMarker(piece) && merged[^1].Length > 0 && !IsMarker(merged[^1]))
                merged[^1] += piece;
            else if (piece.Length > 0)
                merged.Add(piece);
        }
        return merged;
    }

    static bool IsMarker(string piece) => piece is Hole or PathPiece or Self;

    void Command(string file, int line, List<string> program, List<string>? raw, List<List<string>> list, JsonObject context)
    {
        var name = Program(program);
        var tokens = new JsonArray();
        foreach (var token in (raw is null ? [] : Split(raw)).Concat(list))
            tokens.Add(Token(token));
        var text = raw is not null && raw.All(p => !IsMarker(p)) && list.Count == 0 ? string.Concat(raw) : null;
        if (name is null)
            Emit(file, line, "unreadable", "the program this starts is built from values the check cannot read", null, context);
        else
        {
            context["raw"] = text;
            context["via"] = "System.Diagnostics.Process.Start";
            context["path"] = program.All(p => !IsMarker(p)) ? string.Concat(program) : null;
            Emit(file, line, "command", name, tokens, context);
        }
    }

    static string? Program(List<string> pieces)
    {
        if (pieces.Count == 1 && pieces[0] == Self)
            return "<self>";
        if (pieces.Count == 0 || IsMarker(pieces[^1]))
            return null;
        var last = pieces[^1];
        var joined = System.Text.RegularExpressions.Regex.Match(last, @"[^\\/]+\.(exe|com)/[^\\/]+$", System.Text.RegularExpressions.RegexOptions.IgnoreCase);
        if (joined.Success)
            return joined.Value;
        var cut = last.LastIndexOfAny(['\\', '/']);
        if (cut < 0 && pieces.Count > 1)
            return null;
        var name = last[(cut + 1)..];
        return name.Length > 0 ? name : null;
    }

    static List<List<string>> Split(List<string> pieces)
    {
        var tokens = new List<List<string>>();
        List<string>? current = null;
        var quoted = false;
        foreach (var piece in pieces)
        {
            if (IsMarker(piece))
            {
                (current ??= []).Add(piece);
                continue;
            }
            foreach (var letter in piece)
            {
                if (letter == '"')
                {
                    quoted = !quoted;
                    current ??= [];
                }
                else if (char.IsWhiteSpace(letter) && !quoted)
                {
                    if (current is not null)
                        tokens.Add(current);
                    current = null;
                }
                else
                {
                    current ??= [];
                    if (current.Count > 0 && !IsMarker(current[^1]))
                        current[^1] += letter;
                    else
                        current.Add(letter.ToString());
                }
            }
        }
        if (current is not null)
            tokens.Add(current);
        return tokens;
    }

    static JsonNode? Token(List<string> pieces)
    {
        if (pieces.All(p => !IsMarker(p)))
            return JsonValue.Create(string.Concat(pieces));
        if (pieces.Count > 0 && pieces[0] == PathPiece)
            return new JsonObject { ["path"] = true, ["name"] = Program(pieces) };
        if (pieces.Count > 0 && !IsMarker(pieces[0]))
            return new JsonObject { ["prefix"] = pieces[0], ["name"] = Program(pieces) };
        return null;
    }
}

sealed class Loader : IAnalyzerAssemblyLoader
{
    public void AddDependencyLocation(string fullPath) { }

    public System.Reflection.Assembly LoadFromPath(string fullPath) =>
        System.Runtime.Loader.AssemblyLoadContext.Default.LoadFromAssemblyPath(fullPath);
}

sealed class Options(AnalyzerConfigSet configs) : Microsoft.CodeAnalysis.Diagnostics.AnalyzerConfigOptionsProvider
{
    public override Microsoft.CodeAnalysis.Diagnostics.AnalyzerConfigOptions GlobalOptions { get; } = new Values(configs.GlobalConfigOptions.AnalyzerOptions);

    public override Microsoft.CodeAnalysis.Diagnostics.AnalyzerConfigOptions GetOptions(SyntaxTree tree) =>
        new Values(configs.GetOptionsForSourcePath(tree.FilePath).AnalyzerOptions.AddRange(configs.GlobalConfigOptions.AnalyzerOptions.Where(p => !configs.GetOptionsForSourcePath(tree.FilePath).AnalyzerOptions.ContainsKey(p.Key))));

    public override Microsoft.CodeAnalysis.Diagnostics.AnalyzerConfigOptions GetOptions(AdditionalText text) => GlobalOptions;

    sealed class Values(System.Collections.Immutable.ImmutableDictionary<string, string> values) : Microsoft.CodeAnalysis.Diagnostics.AnalyzerConfigOptions
    {
        public override bool TryGetValue(string key, [System.Diagnostics.CodeAnalysis.NotNullWhen(true)] out string? value) => values.TryGetValue(key, out value);
    }
}
