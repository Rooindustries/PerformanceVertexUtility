using System;
using System.IO;
using System.Text.Json;
using System.Threading.Tasks;
using RooIndustries.OptimizationSuite.Models;

namespace RooIndustries.OptimizationSuite.Services;

public sealed class SampleDataService
{
    private readonly BackendLocator _locator;

    private static readonly JsonSerializerOptions JsonOptions = JsonTolerance.CreateOptions();

    public SampleDataService(BackendLocator locator)
    {
        _locator = locator;
    }

    public Task<NvidiaProfileCatalog> GetNvidiaProfilesAsync() => LoadAsync<NvidiaProfileCatalog>("nvidia-profile-catalog.sample.json");

    private async Task<T> LoadAsync<T>(string sampleFileName)
    {
        var dir = _locator.SamplesDirectory;
        if (dir is null)
        {
            throw new SampleDataException(AppLog.MissingFiles);
        }

        var path = Path.Combine(dir, sampleFileName);
        if (!File.Exists(path))
        {
            AppLog.Write("data", "Missing " + path);
            throw new SampleDataException(AppLog.MissingFiles);
        }

        try
        {
            await using var stream = File.OpenRead(path);
            var result = await JsonSerializer.DeserializeAsync<T>(stream, JsonOptions).ConfigureAwait(false);
            return result ?? throw new SampleDataException($"Sample file deserialized to null: {sampleFileName}");
        }
        catch (JsonException ex)
        {
            throw new SampleDataException($"Sample file is not valid JSON: {sampleFileName}", ex);
        }
    }
}

public sealed class SampleDataException : Exception
{
    public SampleDataException(string message, Exception? inner = null) : base(message, inner)
    {
    }
}
