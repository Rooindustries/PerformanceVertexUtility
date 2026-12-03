using System;
using System.Collections.Generic;
using System.IO;
using System.Text.Json;
using System.Threading.Tasks;

namespace RooIndustries.OptimizationSuite.Services;

public sealed class SettingsStore
{
    private readonly string _filePath;
    private Dictionary<string, string> _values;
    private bool _loaded;
    private readonly Dictionary<string, string> _unsaved = new();

    public SettingsStore()
    {
        var root = RooIndustries.Optimizer.BrandCompatibility.LocalDataRoot;
        Directory.CreateDirectory(root);
        _filePath = Path.Combine(root, "settings.json");
        _loaded = TryLoad(_filePath, out _values, out _, allowMissing: true);
    }

    public bool Unsettled { get { lock (_unsaved) return _unsaved.Count > 0; } }

    public string? Get(string key)
    {
        lock (_unsaved) if (_unsaved.TryGetValue(key, out var unsaved)) return unsaved;
        return _values.TryGetValue(key, out var value) ? value : null;
    }

    public Task<string?> SetAsync(string key, string value)
    {
        lock (_unsaved) _unsaved[key] = value;
        return RooIndustriesFileReplace.Later(_filePath, SaveUnsaved);
    }

    public Task<string?> SettleAsync() => RooIndustriesFileReplace.Settle(_filePath);

    private string? SaveUnsaved()
    {
        Dictionary<string, string> changes;
        lock (_unsaved) changes = new(_unsaved);
        if (changes.Count == 0) return null;
        var error = Set(changes);
        lock (_unsaved)
            foreach (var pair in changes)
                if (_unsaved.TryGetValue(pair.Key, out var value) && value == pair.Value) _unsaved.Remove(pair.Key);
        return error;
    }

    public string? Set(string key, string value) => Set(new Dictionary<string, string> { [key] = value });

    private string? Set(Dictionary<string, string> changes)
    {
        try
        {
            if (TryLoad(_filePath, out var latest, out var loadError, allowMissing: !_loaded))
            {
                _values = latest;
                _loaded = true;
            }
            else if (!_loaded) return loadError;
            var updated = new Dictionary<string, string>(_values);
            foreach (var pair in changes) updated[pair.Key] = pair.Value;
            RooIndustries.Optimizer.OperationFiles.Write(_filePath, updated);
            _values = updated;
            return null;
        }
        catch (Exception error)
        {
            return error.Message;
        }
    }

    private static bool TryLoad(string path, out Dictionary<string, string> values, out string? error, bool allowMissing = false)
    {
        values = new();
        error = null;
        try
        {
            values = JsonSerializer.Deserialize<Dictionary<string, string>>(RooIndustries.Optimizer.OperationFiles.ReadAllText(path))
                ?? throw new JsonException("The settings file is empty.");
            return true;
        }
        catch (JsonException failure)
        {
            try
            {
                var archive = path + ".corrupt-" + DateTime.UtcNow.ToString("yyyyMMddTHHmmssfffffffZ") + "-" + Guid.NewGuid().ToString("N");
                File.Move(path, archive);
                AppLog.Write("settings", "The settings file contained invalid JSON. Kept it at " + archive + ": " + failure.Message);
                return allowMissing;
            }
            catch (Exception archiveError) { error = archiveError.Message; return false; }
        }
        catch (FileNotFoundException failure) { error = failure.Message; return allowMissing; }
        catch (Exception failure)
        {
            error = failure.Message;
            return false;
        }
    }
}
