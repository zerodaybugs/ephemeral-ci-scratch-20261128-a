using System.Data;
using System.Diagnostics;
using System.Reflection;
using System.Text.Json;
using System.Xml;
using System.Xml.Linq;
using System.Xml.Schema;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.Abstractions;
using Microsoft.AspNetCore.Mvc.ModelBinding;
using Microsoft.AspNetCore.Mvc.ModelBinding.Metadata;
using Microsoft.AspNetCore.Mvc.ModelBinding.Validation;
using Microsoft.AspNetCore.Routing;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;

internal static class Program
{
    private static readonly string[] ScenarioNames =
    [
        "xelement-wide-runtime",
        "xelement-wide-declared-object",
        "xelement-wide-declared-xobject",
        "xdocument-wide-runtime",
        "xdocument-wide-declared-object",
        "derived-xelement-wide-runtime",
        "xmldocument-wide-runtime",
        "xmldocument-wide-declared-object",
        "xmldocument-wide-declared-xmlnode",
        "derived-xmldocument-wide-runtime",
        "object-envelope-xelement",
        "object-envelope-xmldocument",
        "xobject-envelope-xelement",
        "xmlnode-envelope-xmldocument",
        "list-object-xelements",
        "list-xelement",
        "array-object-xmlnodes",
        "dictionary-object-xelements",
        "xstreamingelement-runtime",
        "xmlschema-runtime",
        "datatable-runtime",
        "dataset-runtime"
    ];

    public static int Main(string[] args)
    {
        try
        {
            if (args.Length == 0 || string.Equals(args[0], "help", StringComparison.OrdinalIgnoreCase))
            {
                Console.WriteLine("Usage: list | catalog <serializer|datacontract> | scenario <serializer|datacontract> <name> [scale]");
                return 0;
            }

            if (string.Equals(args[0], "list", StringComparison.OrdinalIgnoreCase))
            {
                foreach (string name in ScenarioNames)
                {
                    Console.WriteLine(name);
                }
                return 0;
            }

            string formatter = args.Length > 1 ? args[1] : "serializer";
            using ServiceProvider serviceProvider = BuildServices(formatter);

            if (string.Equals(args[0], "catalog", StringComparison.OrdinalIgnoreCase))
            {
                WriteCatalog(serviceProvider, formatter);
                return 0;
            }

            if (!string.Equals(args[0], "scenario", StringComparison.OrdinalIgnoreCase) || args.Length < 3)
            {
                throw new ArgumentException("Expected: scenario <serializer|datacontract> <name> [scale]");
            }

            string scenarioName = args[2];
            int scale = args.Length > 3 && int.TryParse(args[3], out int parsed) ? parsed : 2_000;
            Scenario scenario = BuildScenario(scenarioName, scale);
            RunScenario(serviceProvider, formatter, scenario, scale);
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine(JsonSerializer.Serialize(new
            {
                result = "HARNESS_EXCEPTION",
                type = ex.GetType().FullName,
                ex.Message,
                stack = ex.StackTrace,
                runtime = Environment.Version.ToString(),
                framework = AppContext.TargetFrameworkName
            }, JsonOptions));
            return 2;
        }
    }

    private static ServiceProvider BuildServices(string formatter)
    {
        var services = new ServiceCollection();
        services.AddLogging();
        IMvcBuilder mvc = services.AddControllers();

        if (string.Equals(formatter, "serializer", StringComparison.OrdinalIgnoreCase))
        {
            mvc.AddXmlSerializerFormatters();
        }
        else if (string.Equals(formatter, "datacontract", StringComparison.OrdinalIgnoreCase))
        {
            mvc.AddXmlDataContractSerializerFormatters();
        }
        else
        {
            throw new ArgumentOutOfRangeException(nameof(formatter), formatter, "Unknown formatter mode.");
        }

        return services.BuildServiceProvider(validateScopes: true);
    }

    private static void WriteCatalog(ServiceProvider services, string formatter)
    {
        MvcOptions options = services.GetRequiredService<IOptions<MvcOptions>>().Value;
        IModelMetadataProvider metadataProvider = services.GetRequiredService<IModelMetadataProvider>();

        Type[] types =
        [
            typeof(object),
            typeof(XObject), typeof(XNode), typeof(XContainer), typeof(XElement), typeof(XDocument), typeof(XAttribute), typeof(XStreamingElement),
            typeof(XmlNode), typeof(XmlDocument), typeof(XmlElement), typeof(XmlAttribute), typeof(XmlDocumentFragment), typeof(XmlNodeList),
            typeof(XmlSchema), typeof(DataTable), typeof(DataSet),
            typeof(ObjectEnvelope), typeof(XObjectEnvelope), typeof(XmlNodeEnvelope),
            typeof(List<object>), typeof(List<XElement>), typeof(object[]), typeof(Dictionary<string, object>)
        ];

        var providerRows = options.ModelMetadataDetailsProviders.Select((provider, index) =>
        {
            Type type = provider.GetType();
            PropertyInfo? fullTypeName = type.GetProperty("FullTypeName", BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic);
            PropertyInfo? targetType = type.GetProperty("Type", BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic);
            return new
            {
                index,
                provider = type.AssemblyQualifiedName,
                fullTypeName = fullTypeName?.GetValue(provider)?.ToString(),
                targetType = (targetType?.GetValue(provider) as Type)?.AssemblyQualifiedName
            };
        }).ToArray();

        object[] metadataRows = types.Select<Type, object>(type =>
        {
            try
            {
                ModelMetadata metadata = metadataProvider.GetMetadataForType(type);
                return new
                {
                    type = type.AssemblyQualifiedName,
                    success = true,
                    validateChildren = metadata.ValidateChildren,
                    isComplexType = metadata.IsComplexType,
                    isEnumerableType = metadata.IsEnumerableType,
                    hasValidators = metadata.HasValidators,
                    exception = (string?)null
                };
            }
            catch (Exception ex)
            {
                return new
                {
                    type = type.AssemblyQualifiedName,
                    success = false,
                    validateChildren = false,
                    isComplexType = false,
                    isEnumerableType = false,
                    hasValidators = false,
                    exception = ex.GetType().FullName + ": " + ex.Message
                };
            }
        }).ToArray();

        Console.WriteLine(JsonSerializer.Serialize(new
        {
            kind = "catalog",
            formatter,
            runtime = Environment.Version.ToString(),
            framework = AppContext.TargetFrameworkName,
            os = Environment.OSVersion.ToString(),
            processArchitecture = System.Runtime.InteropServices.RuntimeInformation.ProcessArchitecture.ToString(),
            inputFormatters = options.InputFormatters.Select(f => f.GetType().AssemblyQualifiedName).ToArray(),
            providers = providerRows,
            metadata = metadataRows
        }, JsonOptions));
    }

    private static void RunScenario(ServiceProvider services, string formatter, Scenario scenario, int scale)
    {
        IObjectModelValidator validator = services.GetRequiredService<IObjectModelValidator>();
        IModelMetadataProvider metadataProvider = services.GetRequiredService<IModelMetadataProvider>();

        var httpContext = new DefaultHttpContext { RequestServices = services };
        var actionContext = new ActionContext(
            httpContext,
            new RouteData(),
            new ActionDescriptor(),
            new ModelStateDictionary());

        ValidationStateDictionary? validationState = null;
        if (scenario.DeclaredType is not null)
        {
            validationState = new ValidationStateDictionary
            {
                [scenario.Model] = new ValidationStateEntry
                {
                    Key = "model",
                    Metadata = metadataProvider.GetMetadataForType(scenario.DeclaredType)
                }
            };
        }

        GC.Collect(2, GCCollectionMode.Forced, blocking: true, compacting: true);
        GC.WaitForPendingFinalizers();
        GC.Collect(2, GCCollectionMode.Forced, blocking: true, compacting: true);

        long allocatedBefore = GC.GetTotalAllocatedBytes(precise: true);
        using Process process = Process.GetCurrentProcess();
        process.Refresh();
        long privateBefore = process.PrivateMemorySize64;
        long workingSetBefore = process.WorkingSet64;
        int gen0Before = GC.CollectionCount(0);
        int gen1Before = GC.CollectionCount(1);
        int gen2Before = GC.CollectionCount(2);
        var stopwatch = Stopwatch.StartNew();

        string result = "PASS";
        string? exception = null;
        try
        {
            validator.Validate(actionContext, validationState, "model", scenario.Model);
        }
        catch (Exception ex)
        {
            result = "VALIDATION_EXCEPTION";
            exception = ex.GetType().FullName + ": " + ex.Message;
        }

        stopwatch.Stop();
        long allocatedAfter = GC.GetTotalAllocatedBytes(precise: true);
        process.Refresh();

        Console.WriteLine(JsonSerializer.Serialize(new
        {
            kind = "scenario",
            formatter,
            scenario = scenario.Name,
            scale,
            result,
            exception,
            runtime = Environment.Version.ToString(),
            framework = AppContext.TargetFrameworkName,
            modelType = scenario.Model.GetType().AssemblyQualifiedName,
            declaredType = scenario.DeclaredType?.AssemblyQualifiedName,
            elapsedMilliseconds = stopwatch.Elapsed.TotalMilliseconds,
            allocatedBytes = allocatedAfter - allocatedBefore,
            privateBytesBefore = privateBefore,
            privateBytesAfter = process.PrivateMemorySize64,
            privateBytesDelta = process.PrivateMemorySize64 - privateBefore,
            workingSetBefore,
            workingSetAfter = process.WorkingSet64,
            workingSetDelta = process.WorkingSet64 - workingSetBefore,
            gen0Collections = GC.CollectionCount(0) - gen0Before,
            gen1Collections = GC.CollectionCount(1) - gen1Before,
            gen2Collections = GC.CollectionCount(2) - gen2Before,
            modelStateCount = actionContext.ModelState.Count,
            modelStateErrorCount = actionContext.ModelState.ErrorCount,
            modelStateKeys = actionContext.ModelState.Keys.Take(20).ToArray()
        }, JsonOptions));
    }

    private static Scenario BuildScenario(string name, int scale)
    {
        if (!ScenarioNames.Contains(name, StringComparer.Ordinal))
        {
            throw new ArgumentOutOfRangeException(nameof(name), name, "Unknown scenario.");
        }

        return name switch
        {
            "xelement-wide-runtime" => new(name, BuildXElement(scale), null),
            "xelement-wide-declared-object" => new(name, BuildXElement(scale), typeof(object)),
            "xelement-wide-declared-xobject" => new(name, BuildXElement(scale), typeof(XObject)),
            "xdocument-wide-runtime" => new(name, new XDocument(BuildXElement(scale)), null),
            "xdocument-wide-declared-object" => new(name, new XDocument(BuildXElement(scale)), typeof(object)),
            "derived-xelement-wide-runtime" => new(name, BuildDerivedXElement(scale), null),
            "xmldocument-wide-runtime" => new(name, BuildXmlDocument(scale), null),
            "xmldocument-wide-declared-object" => new(name, BuildXmlDocument(scale), typeof(object)),
            "xmldocument-wide-declared-xmlnode" => new(name, BuildXmlDocument(scale), typeof(XmlNode)),
            "derived-xmldocument-wide-runtime" => new(name, BuildDerivedXmlDocument(scale), null),
            "object-envelope-xelement" => new(name, new ObjectEnvelope { Value = BuildXElement(scale) }, null),
            "object-envelope-xmldocument" => new(name, new ObjectEnvelope { Value = BuildXmlDocument(scale) }, null),
            "xobject-envelope-xelement" => new(name, new XObjectEnvelope { Value = BuildXElement(scale) }, null),
            "xmlnode-envelope-xmldocument" => new(name, new XmlNodeEnvelope { Value = BuildXmlDocument(scale) }, null),
            "list-object-xelements" => new(name, new List<object> { BuildXElement(scale) }, null),
            "list-xelement" => new(name, new List<XElement> { BuildXElement(scale) }, null),
            "array-object-xmlnodes" => new(name, new object[] { BuildXmlDocument(scale) }, null),
            "dictionary-object-xelements" => new(name, new Dictionary<string, object> { ["payload"] = BuildXElement(scale) }, null),
            "xstreamingelement-runtime" => new(name, BuildStreamingElement(scale), null),
            "xmlschema-runtime" => new(name, BuildXmlSchema(scale), null),
            "datatable-runtime" => new(name, BuildDataTable(scale), null),
            "dataset-runtime" => new(name, BuildDataSet(scale), null),
            _ => throw new UnreachableException()
        };
    }

    private static XElement BuildXElement(int width)
    {
        var root = new XElement("root");
        for (int i = 0; i < width; i++)
        {
            root.Add(new XElement("n", new XAttribute("i", i), "v"));
        }
        return root;
    }

    private static DerivedXElement BuildDerivedXElement(int width)
    {
        var root = new DerivedXElement("root");
        for (int i = 0; i < width; i++)
        {
            root.Add(new XElement("n", new XAttribute("i", i), "v"));
        }
        return root;
    }

    private static XmlDocument BuildXmlDocument(int width)
    {
        var document = new XmlDocument();
        XmlElement root = document.CreateElement("root");
        document.AppendChild(root);
        for (int i = 0; i < width; i++)
        {
            XmlElement child = document.CreateElement("n");
            child.SetAttribute("i", i.ToString(System.Globalization.CultureInfo.InvariantCulture));
            child.InnerText = "v";
            root.AppendChild(child);
        }
        return document;
    }

    private static DerivedXmlDocument BuildDerivedXmlDocument(int width)
    {
        var document = new DerivedXmlDocument();
        XmlElement root = document.CreateElement("root");
        document.AppendChild(root);
        for (int i = 0; i < width; i++)
        {
            XmlElement child = document.CreateElement("n");
            child.InnerText = "v";
            root.AppendChild(child);
        }
        return document;
    }

    private static XStreamingElement BuildStreamingElement(int width)
    {
        IEnumerable<XElement> Elements()
        {
            for (int i = 0; i < width; i++)
            {
                yield return new XElement("n", new XAttribute("i", i), "v");
            }
        }

        return new XStreamingElement("root", Elements());
    }

    private static XmlSchema BuildXmlSchema(int width)
    {
        var schema = new XmlSchema();
        for (int i = 0; i < width; i++)
        {
            schema.Items.Add(new XmlSchemaElement { Name = "e" + i, SchemaTypeName = new XmlQualifiedName("string", XmlSchema.Namespace) });
        }
        return schema;
    }

    private static DataTable BuildDataTable(int rows)
    {
        var table = new DataTable("t");
        table.Columns.Add("id", typeof(int));
        table.Columns.Add("value", typeof(string));
        for (int i = 0; i < rows; i++)
        {
            table.Rows.Add(i, "v");
        }
        return table;
    }

    private static DataSet BuildDataSet(int rows)
    {
        var set = new DataSet("s");
        set.Tables.Add(BuildDataTable(rows));
        return set;
    }

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true
    };

    private sealed record Scenario(string Name, object Model, Type? DeclaredType);

    private sealed class ObjectEnvelope
    {
        public object? Value { get; set; }
    }

    private sealed class XObjectEnvelope
    {
        public XObject? Value { get; set; }
    }

    private sealed class XmlNodeEnvelope
    {
        public XmlNode? Value { get; set; }
    }

    private sealed class DerivedXElement : XElement
    {
        public DerivedXElement(XName name) : base(name) { }
    }

    private sealed class DerivedXmlDocument : XmlDocument
    {
    }
}
