using System;
using System.Collections.Generic;
using System.IO;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace RooIndustries.OptimizationSuite.Services;

public sealed class SettingsStore
{
    private readonly string _filePath;
    private Dictionary<string, string>? _values;
    private Exception? _loadError;

    public bool IsReady => _loadError is null;

    public SettingsStore()
    {
        var root = RooIndustries.Optimizer.BrandCompatibility.LocalDataRoot;
        Directory.CreateDirectory(root);
        _filePath = Path.Combine(root, "settings.json");
        (_values, _loadError) = Load();
    }

    public async Task WaitUntilReadyAsync(CancellationToken cancellation)
    {
        while (!IsReady)
        {
            await Task.Delay(500, cancellation);
            (_values, _loadError) = await Task.Run(Load, cancellation);
        }
    }

    public string? Get(string key)
    {
        if (_loadError is not null) throw _loadError;
        return _values?.GetValueOrDefault(key);
    }

    public string? Set(string key, string value)
    {
        try
        {
            if (_loadError is not null) return _loadError.Message;
            var (latest, error) = Load();
            if (error is not null) return error.Message;
            var updated = new Dictionary<string, string>(latest ?? _values ?? []) { [key] = value };
            RooIndustries.Optimizer.OperationFiles.Write(_filePath, updated);
            _values = updated;
            return null;
        }
        catch (Exception error)
        {
            return error.Message;
        }
    }

    private (Dictionary<string, string>? Values, Exception? Error) Load()
    {
        try
        {
            var values = RooIndustries.Optimizer.OperationFiles.ReadText(_filePath, text =>
                JsonSerializer.Deserialize<Dictionary<string, string>>(text) ?? throw new JsonException("The settings file is empty."));
            return (values, null);
        }
        catch (JsonException failure)
        {
            try
            {
                var archive = _filePath + ".corrupt-" + DateTime.UtcNow.ToString("yyyyMMddTHHmmssfffffffZ") + "-" + Guid.NewGuid().ToString("N");
                RooIndustries.Optimizer.OperationFiles.Retire(_filePath, archive);
                AppLog.Write("settings", "The settings file contained invalid JSON. Kept it at " + archive + ": " + failure.Message);
                return (null, null);
            }
            catch (Exception archiveError) { return (null, archiveError); }
        }
        catch (FileNotFoundException) { return (null, null); }
        catch (DirectoryNotFoundException) { return (null, null); }
        catch (Exception failure) { return (null, failure); }
    }
}
