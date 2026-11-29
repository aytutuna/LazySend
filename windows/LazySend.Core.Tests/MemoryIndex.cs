using LazySend.Core;

namespace LazySend.Core.Tests;

/// <summary>The ids received from each phone, kept in memory.</summary>
internal sealed class MemoryIndex : IReceivedIndex
{
    private readonly HashSet<(string, string)> _ids = [];

    public bool Contains(string deviceId, string sourceId) => _ids.Contains((deviceId, sourceId));

    public void Add(string deviceId, string sourceId) => _ids.Add((deviceId, sourceId));
}
