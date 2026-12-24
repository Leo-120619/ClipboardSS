namespace ClipboardSS.Core.Selection;

public enum ScreenTextSource
{
    Accessibility,
    Ocr,
}

public enum ScreenTextJoinMode
{
    Lines,
    Spaces,
}

public sealed record ScreenTextBlock
{
    public required string Id { get; init; }
    public required string Text { get; set; }
    public required RectD Bounds { get; set; }
    public required uint DisplayId { get; set; }
    public required ScreenTextSource Source { get; set; }
    public string? LineId { get; set; }
    public PointD Center => Bounds.Center;
}

/// <summary>The words found on the screen, and which of them are selected. Mirrors ScreenTextSelectionState.swift.</summary>
public sealed class ScreenTextSelectionState
{
    /// <summary>The text area each word belongs to, by id.</summary>
    private readonly Dictionary<string, TextRegion> _regions;

    public ScreenTextSelectionState(
        IEnumerable<ScreenTextBlock> blocks,
        IEnumerable<string>? selectedIds = null,
        string? anchorId = null,
        ScreenTextJoinMode joinMode = ScreenTextJoinMode.Lines)
    {
        Blocks = OrderedForReading(Deduplicated(blocks));
        _regions = FindRegions(Blocks);
        SelectedIds = selectedIds?.ToHashSet(StringComparer.Ordinal)
            ?? new HashSet<string>(StringComparer.Ordinal);
        AnchorId = anchorId;
        JoinMode = joinMode;
    }

    public IReadOnlyList<ScreenTextBlock> Blocks { get; }
    public HashSet<string> SelectedIds { get; private set; }
    public string? AnchorId { get; private set; }
    public ScreenTextJoinMode JoinMode { get; set; }
    public bool CanCopySelection => SelectedIds.Count > 0;
    public string SelectedText => JoinedText(JoinMode);

    public string JoinedText(ScreenTextJoinMode mode) =>
        Join(Blocks.Where(block => SelectedIds.Contains(block.Id)), mode);

    public static string JoinedText(
        IEnumerable<ScreenTextBlock> blocks,
        ScreenTextJoinMode mode) =>
        Join(OrderedForReading(Deduplicated(blocks)), mode);

    public void Toggle(string id)
    {
        if (!SelectedIds.Remove(id))
        {
            SelectedIds.Add(id);
            AnchorId = id;
        }
    }

    public void Select(string id)
    {
        SelectedIds = new HashSet<string>([id], StringComparer.Ordinal);
        AnchorId = id;
    }

    public void Extend(string id)
    {
        if ((AnchorId ?? SelectedIds.FirstOrDefault()) is not { } anchor)
        {
            Select(id);
        }
        else if (Find(anchor) is { } start && Find(id) is { } end)
        {
            SelectRange(start, end.Center);
        }
    }

    public void SelectLine(string id)
    {
        var block = Blocks.FirstOrDefault(item => item.Id == id);
        if (block is null)
        {
            return;
        }

        var lineBlocks = Blocks
            .Where(item => item.LineId == block.LineId && item.DisplayId == block.DisplayId)
            .ToArray();
        SelectedIds = lineBlocks.Select(item => item.Id).ToHashSet(StringComparer.Ordinal);
        AnchorId = lineBlocks.FirstOrDefault()?.Id;
    }

    public void SelectAll(uint displayId)
    {
        var onDisplay = Blocks.Where(block => block.DisplayId == displayId).ToArray();
        SelectedIds = onDisplay.Select(block => block.Id).ToHashSet(StringComparer.Ordinal);
        AnchorId = onDisplay.FirstOrDefault()?.Id;
    }

    public void ClearSelection()
    {
        SelectedIds.Clear();
        AnchorId = null;
    }

    public void SelectBlocks(RectD selectionBounds)
    {
        var bounds = selectionBounds.Standardized;
        var inRange = Blocks.Where(block => bounds.Contains(block.Center)).ToArray();
        SelectedIds = inRange.Select(block => block.Id).ToHashSet(StringComparer.Ordinal);
        AnchorId = inRange.FirstOrDefault()?.Id;
    }

    public void SelectRange(PointD startPoint, PointD endPoint)
    {
        if (Closest(startPoint, Blocks) is { } start)
        {
            SelectRange(start, endPoint);
        }
    }

    public void ExtendRange(PointD endPoint)
    {
        if ((AnchorId ?? SelectedIds.FirstOrDefault()) is { } anchor && Find(anchor) is { } start)
        {
            SelectRange(start, endPoint);
        }
    }

    /// <summary>
    /// Selects the text from <paramref name="start"/> to the word closest to <paramref name="point"/>, in reading
    /// order. It can run on into the text above or below, such as the next paragraph, but not into the text
    /// beside it: another column or window.
    /// </summary>
    private void SelectRange(ScreenTextBlock start, PointD point)
    {
        var first = _regions[start.Id];
        if (Closest(point, InColumnOf(first)) is not { } end)
        {
            return;
        }

        var last = _regions[end.Id];
        var area = first == last ? In(first) : InColumnOf(first).Intersect(InColumnOf(last));
        var ids = area.Select(block => block.Id).ToList();
        var (from, to) = (ids.IndexOf(start.Id), ids.IndexOf(end.Id));
        SelectedIds = ids.Skip(Math.Min(from, to)).Take(Math.Abs(to - from) + 1).ToHashSet(StringComparer.Ordinal);
        AnchorId = start.Id;
    }

    private ScreenTextBlock? Find(string id) => Blocks.FirstOrDefault(block => block.Id == id);
    private ScreenTextBlock[] In(TextRegion region) => Blocks.Where(block => _regions[block.Id] == region).ToArray();
    private ScreenTextBlock[] InColumnOf(TextRegion region) => Blocks.Where(block => _regions[block.Id].SharesColumn(region)).ToArray();

    /// <summary>
    /// The word a drag means at <paramref name="point"/>. Beside the text that is the end of the line at that
    /// height, even if a longer line above or below it ends closer.
    /// </summary>
    private ScreenTextBlock? Closest(PointD point, IReadOnlyList<ScreenTextBlock> blocks)
    {
        if (blocks.Where(block => block.Bounds.Contains(point)).MinBy(block => SquaredDistance(point, block.Center)) is { } hit)
        {
            return hit;
        }

        if (blocks.MinBy(block => SquaredDistance(point, block.Bounds)) is not { } nearest)
        {
            return null;
        }

        var region = In(_regions[nearest.Id]);
        var lines = region.GroupBy(LineKey).ToDictionary(line => line.Key, BoundsOf);
        return region.MinBy(block =>
        {
            var line = lines[LineKey(block)];
            // A step up or down counts like 50 to the side.
            var distance = Gap(point.X, block.Bounds.MinX, block.Bounds.MaxX) + (50 * Gap(point.Y, line.MinY, line.MaxY));
            return (distance, SquaredDistance(point, block.Bounds));
        });
    }

    private static double SquaredDistance(PointD point, PointD other) => SquaredDistance(point, new RectD(other.X, other.Y, 0, 0));

    /// <summary>Up and down count three times, since a line runs sideways.</summary>
    private static double SquaredDistance(PointD point, RectD bounds)
    {
        var deltaX = Gap(point.X, bounds.MinX, bounds.MaxX);
        var deltaY = 3 * Gap(point.Y, bounds.MinY, bounds.MaxY);
        return (deltaX * deltaX) + (deltaY * deltaY);
    }

    /// <summary>How far a value is outside a range.</summary>
    private static double Gap(double value, double lower, double upper) => Math.Max(0, Math.Max(lower - value, value - upper));

    public static IReadOnlyList<ScreenTextBlock> Deduplicated(IEnumerable<ScreenTextBlock> blocks)
    {
        var sourcePreferred = blocks.OrderBy(block => block, SourcePreferredComparer.Instance);
        var accepted = new List<ScreenTextBlock>();
        foreach (var block in sourcePreferred)
        {
            if (!accepted.Any(existing => IsDuplicate(existing, block)))
            {
                accepted.Add(block with { });
            }
        }

        accepted.Sort(StrictPositionComparer.Instance);
        return accepted;
    }

    private static string Join(IEnumerable<ScreenTextBlock> blocks, ScreenTextJoinMode mode)
    {
        var prepared = blocks.ToArray();
        if (prepared.Length == 0)
        {
            return string.Empty;
        }

        if (mode == ScreenTextJoinMode.Spaces)
        {
            return string.Join(" ", prepared.Select(block => block.Text));
        }

        var result = new System.Text.StringBuilder();
        string? previousLineId = null;
        uint? previousDisplayId = null;
        foreach (var block in prepared)
        {
            if (previousLineId is not null)
            {
                result.Append(previousDisplayId == block.DisplayId && previousLineId == block.LineId
                    ? ' '
                    : '\n');
            }

            result.Append(block.Text);
            previousLineId = block.LineId;
            previousDisplayId = block.DisplayId;
        }

        return result.ToString();
    }

    /// <summary>Orders blocks top to bottom by line, then left to right within each line.</summary>
    private static ScreenTextBlock[] OrderedForReading(IReadOnlyList<ScreenTextBlock> blocks)
    {
        var lined = WithLines(blocks);
        var lineTops = lined.GroupBy(LineKey).ToDictionary(line => line.Key, line => line.Min(block => block.Bounds.MinY));
        return lined
            .OrderBy(block => block.DisplayId)
            .ThenBy(block => lineTops[LineKey(block)])
            .ThenBy(block => LineKey(block).LineId, StringComparer.Ordinal)
            .ThenBy(block => block.Bounds.MinX)
            .ThenBy(block => block.Id, StringComparer.Ordinal)
            .ToArray();
    }

    private static (uint DisplayId, string LineId) LineKey(ScreenTextBlock block) => (block.DisplayId, block.LineId ?? block.Id);

    /// <summary>
    /// Puts blocks without a line into lines by their vertical center. Blocks that already have one, such as
    /// the words of one recognized line, keep it.
    /// </summary>
    private static List<ScreenTextBlock> WithLines(IReadOnlyList<ScreenTextBlock> blocks)
    {
        var lined = blocks.Where(block => block.LineId is not null).ToList();
        foreach (var display in blocks.Where(block => block.LineId is null).GroupBy(block => block.DisplayId))
        {
            var line = 0;
            double center = 0, height = 0;
            foreach (var block in display.OrderBy(block => block.Center.Y).ThenBy(block => block.Bounds.MinX))
            {
                var bounds = block.Bounds;
                // The same line when it shares 40% of the smaller height with it, which allows for mixed
                // font sizes and slight drift.
                var shared = Math.Min(bounds.MaxY, center + (height / 2)) - Math.Max(bounds.MinY, center - (height / 2));
                var smallerHeight = Math.Min(bounds.NormalizedHeight, height);
                if (smallerHeight > 0 && shared / smallerHeight >= 0.4)
                {
                    center = (center + bounds.Center.Y) / 2;
                    height = (height + bounds.NormalizedHeight) / 2;
                }
                else
                {
                    line += 1;
                    center = bounds.Center.Y;
                    height = bounds.NormalizedHeight;
                }

                lined.Add(block with { LineId = $"{display.Key}:{line}" });
            }
        }

        return lined;
    }

    /// <summary>
    /// Finds the text areas, such as the columns of a page or windows next to each other. An area is made of
    /// pieces of lines that lie closely above one another.
    /// </summary>
    private static Dictionary<string, TextRegion> FindRegions(IReadOnlyList<ScreenTextBlock> blocks)
    {
        var regions = new Dictionary<string, TextRegion>(StringComparer.Ordinal);
        var left = blocks.GroupBy(LineKey).SelectMany(Fragments).ToList();
        while (left.Count > 0)
        {
            var fragments = new List<LineFragment> { left[0] };
            left.RemoveAt(0);
            // Grows while pieces that belong to it are added.
            for (var index = 0; index < fragments.Count; index++)
            {
                var fragment = fragments[index];
                fragments.AddRange(left.Where(fragment.IsNextTo));
                left.RemoveAll(fragment.IsNextTo);
            }

            var members = fragments.SelectMany(fragment => fragment.Blocks).ToArray();
            var region = new TextRegion(members[0].DisplayId, BoundsOf(members));
            foreach (var block in members)
            {
                regions[block.Id] = region;
            }
        }

        return regions;
    }

    /// <summary>The pieces of a line between which there is more than a space.</summary>
    private static IEnumerable<LineFragment> Fragments(IEnumerable<ScreenTextBlock> line)
    {
        var piece = new List<ScreenTextBlock>();
        foreach (var block in line.OrderBy(block => block.Bounds.MinX))
        {
            if (piece.Count > 0
                && block.Bounds.MinX - piece[^1].Bounds.MaxX > Math.Max(24, block.Bounds.NormalizedHeight * 1.5))
            {
                yield return new LineFragment(piece);
                piece = [];
            }

            piece.Add(block);
        }

        yield return new LineFragment(piece);
    }

    private static RectD BoundsOf(IEnumerable<ScreenTextBlock> blocks) =>
        blocks.Select(block => block.Bounds).Aggregate((bounds, next) => bounds.Union(next));

    private sealed record TextRegion(uint DisplayId, RectD Bounds)
    {
        /// <summary>Whether the two lie above one another rather than side by side.</summary>
        public bool SharesColumn(TextRegion other) =>
            DisplayId == other.DisplayId && (Bounds == other.Bounds || Bounds.SharedWidth(other.Bounds) >= 0.2);
    }

    private sealed class LineFragment(IReadOnlyList<ScreenTextBlock> blocks)
    {
        private readonly RectD _bounds = BoundsOf(blocks);
        public IReadOnlyList<ScreenTextBlock> Blocks => blocks;

        /// <summary>Whether the two are pieces of neighbouring lines of the same text.</summary>
        public bool IsNextTo(LineFragment other)
        {
            var (display, line) = LineKey(blocks[0]);
            var (otherDisplay, otherLine) = LineKey(other.Blocks[0]);
            var height = Math.Max(_bounds.NormalizedHeight, other._bounds.NormalizedHeight);
            var gap = Math.Max(_bounds.MinY, other._bounds.MinY) - Math.Min(_bounds.MaxY, other._bounds.MaxY);
            return display == otherDisplay && line != otherLine
                && gap <= Math.Max(24, height * 1.5)
                && (_bounds.SharedWidth(other._bounds) >= 0.2
                    || Math.Abs(_bounds.MinX - other._bounds.MinX) <= Math.Max(36, height * 2));
        }
    }

    private static bool IsDuplicate(ScreenTextBlock existing, ScreenTextBlock candidate)
    {
        if (existing.DisplayId != candidate.DisplayId)
        {
            return false;
        }

        if (existing.Source != candidate.Source)
        {
            return IntersectionOverUnion(existing.Bounds, candidate.Bounds) >= 0.5;
        }

        // The texts last: almost no pair gets that far.
        return OverlapRatio(existing.Bounds, candidate.Bounds) >= 0.6
            && Normalize(existing.Text) == Normalize(candidate.Text);
    }

    private static string Normalize(string text) =>
        string.Join(' ', text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries))
            .Trim()
            .ToLowerInvariant();

    private static double OverlapRatio(RectD left, RectD right)
    {
        var intersection = left.Intersection(right);
        var smallerArea = Math.Min(left.Area, right.Area);
        return intersection is null || smallerArea <= 0 ? 0 : intersection.Value.Area / smallerArea;
    }

    private static double IntersectionOverUnion(RectD left, RectD right)
    {
        var intersection = left.Intersection(right);
        if (intersection is null)
        {
            return 0;
        }

        var unionArea = left.Area + right.Area - intersection.Value.Area;
        return unionArea <= 0 ? 0 : intersection.Value.Area / unionArea;
    }

    private sealed class SourcePreferredComparer : IComparer<ScreenTextBlock>
    {
        public static SourcePreferredComparer Instance { get; } = new();

        public int Compare(ScreenTextBlock? left, ScreenTextBlock? right)
        {
            if (ReferenceEquals(left, right)) return 0;
            if (left is null) return -1;
            if (right is null) return 1;
            if (left.Source != right.Source)
                return left.Source == ScreenTextSource.Accessibility ? -1 : 1;
            if (left.DisplayId != right.DisplayId) return left.DisplayId.CompareTo(right.DisplayId);
            return StrictPositionComparer.Instance.Compare(left, right);
        }
    }

    /// <summary>Strict lexicographic (top, left, id) order — transitive, unlike a tolerance.</summary>
    private sealed class StrictPositionComparer : IComparer<ScreenTextBlock>
    {
        public static StrictPositionComparer Instance { get; } = new();

        public int Compare(ScreenTextBlock? left, ScreenTextBlock? right)
        {
            if (ReferenceEquals(left, right)) return 0;
            if (left is null) return -1;
            if (right is null) return 1;
            var byY = left.Bounds.MinY.CompareTo(right.Bounds.MinY);
            if (byY != 0) return byY;
            var byX = left.Bounds.MinX.CompareTo(right.Bounds.MinX);
            return byX != 0 ? byX : string.Compare(left.Id, right.Id, StringComparison.Ordinal);
        }
    }
}
