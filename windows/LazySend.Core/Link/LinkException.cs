namespace LazySend.Core;

/// <summary>A host's refusal: its status and error code, the sentence to show and, for <c>offsetMismatch</c>, where to continue.</summary>
public sealed class LinkException(int status, string code, string message, long? offset = null) : Exception(message)
{
    public int Status { get; } = status;
    public string Code { get; } = code;
    public long? Offset { get; } = offset;
}
