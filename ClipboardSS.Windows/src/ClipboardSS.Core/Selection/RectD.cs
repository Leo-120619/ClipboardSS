namespace ClipboardSS.Core.Selection;

public readonly record struct PointD(double X, double Y);

public readonly record struct RectD(double X, double Y, double Width, double Height)
{
    public double MinX => Math.Min(X, X + Width);
    public double MinY => Math.Min(Y, Y + Height);
    public double MaxX => Math.Max(X, X + Width);
    public double MaxY => Math.Max(Y, Y + Height);
    public double NormalizedWidth => Math.Abs(Width);
    public double NormalizedHeight => Math.Abs(Height);
    public double Area => NormalizedWidth * NormalizedHeight;
    public PointD Center => new((MinX + MaxX) / 2, (MinY + MaxY) / 2);
    public RectD Standardized => new(MinX, MinY, NormalizedWidth, NormalizedHeight);

    public bool Contains(PointD point) =>
        point.X >= MinX && point.X <= MaxX && point.Y >= MinY && point.Y <= MaxY;

    public RectD? Intersection(RectD other)
    {
        var minX = Math.Max(MinX, other.MinX);
        var minY = Math.Max(MinY, other.MinY);
        var maxX = Math.Min(MaxX, other.MaxX);
        var maxY = Math.Min(MaxY, other.MaxY);
        return maxX <= minX || maxY <= minY
            ? null
            : new RectD(minX, minY, maxX - minX, maxY - minY);
    }

    public RectD Union(RectD other)
    {
        var minX = Math.Min(MinX, other.MinX);
        var minY = Math.Min(MinY, other.MinY);
        return new RectD(minX, minY, Math.Max(MaxX, other.MaxX) - minX, Math.Max(MaxY, other.MaxY) - minY);
    }

    /// <summary>How much of the narrower one's width both cover, from 0 to 1.</summary>
    public double SharedWidth(RectD other)
    {
        var narrower = Math.Min(NormalizedWidth, other.NormalizedWidth);
        return narrower > 0 ? Math.Max(0, Math.Min(MaxX, other.MaxX) - Math.Max(MinX, other.MinX)) / narrower : 0;
    }
}
