namespace ClipboardSS.Core.Models;

public sealed record PairedDevice(Guid Id, string Name, string? Host = null, bool Connected = true)
{
    private readonly string _name = SafeName.Device(Name);
    /// <summary>The name the other device chose, cleaned for display.</summary>
    public string Name { get => _name; init => _name = SafeName.Device(value); }
}
