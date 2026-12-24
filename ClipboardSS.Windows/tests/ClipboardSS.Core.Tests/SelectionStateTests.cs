using ClipboardSS.Core.Selection;

namespace ClipboardSS.Core.Tests;

public sealed class SelectionStateTests
{
    [Fact]
    public void OcrSelectionJoinsSelectedBlocksInSourceOrder()
    {
        var selection = new OcrSelectionState([
            new OcrTextBlock("a", "Alpha"),
            new OcrTextBlock("b", "Beta"),
        ]);

        Assert.False(selection.CanCopySelection);
        selection.Toggle("b");
        selection.Toggle("a");

        Assert.True(selection.CanCopySelection);
        Assert.Equal("Alpha\nBeta", selection.SelectedText);
    }

    [Fact]
    public void RectangleSelectionUsesStandardizedBoundsAndBlockCenters()
    {
        var selection = State(
            Block("a", "Alpha", 10, 10, 80, 20),
            Block("b", "Beta", 120, 10, 80, 20, ScreenTextSource.Accessibility),
            Block("c", "Gamma", 260, 10, 80, 20));

        selection.SelectBlocks(new RectD(220, 60, -220, -60));

        Assert.Equal(["a", "b"], selection.SelectedIds.Order());
        Assert.Equal("Alpha Beta", selection.SelectedText);
    }

    [Fact]
    public void SelectedTextUsesReadingOrderNotClickOrder()
    {
        var selection = State(
            Block("top", "First", 20, 20, 80, 18),
            Block("bottom", "Second", 20, 60, 80, 18));

        selection.Toggle("bottom");
        selection.Toggle("top");

        Assert.Equal("First\nSecond", selection.SelectedText);
    }

    [Fact]
    public void DedupePrefersAccessibilityByGeometryEvenWhenTextDiffers()
    {
        var blocks = ScreenTextSelectionState.Deduplicated([
            Block("ocr", "lmport", 20, 20, 100, 20),
            Block("ax", "import", 22, 21, 96, 18, ScreenTextSource.Accessibility),
            Block("distinct", "import", 20, 120, 100, 20),
        ]);

        Assert.Equal(["ax", "distinct"], blocks.Select(block => block.Id));
    }

    [Fact]
    public void ExtendSelectLineAndSelectAllMatchReadingOrderRules()
    {
        var selection = new ScreenTextSelectionState([
            Block("w1", "one", 0, 0, 30, 18),
            Block("w2", "two", 40, 1, 30, 18),
            Block("w3", "three", 0, 60, 50, 18),
            Block("other", "other", 0, 0, 10, 10, displayId: 2),
        ]);

        selection.Select("w1");
        selection.Extend("w3");
        Assert.Equal(["w1", "w2", "w3"], selection.SelectedIds.Order());
        Assert.Equal("w1", selection.AnchorId);

        selection.SelectLine("w2");
        Assert.Equal(["w1", "w2"], selection.SelectedIds.Order());

        selection.SelectAll(1);
        Assert.Equal(["w1", "w2", "w3"], selection.SelectedIds.Order());
    }

    [Fact]
    public void RangeSelectionUsesNearestEndpointsAndCanExtendFromAnchor()
    {
        var selection = State(
            Block("w1", "one", 0, 0, 30, 18),
            Block("w2", "two", 40, 0, 30, 18),
            Block("w3", "three", 0, 30, 50, 18));

        selection.SelectRange(new PointD(2, 2), new PointD(45, 2));
        Assert.Equal(["w1", "w2"], selection.SelectedIds.Order());
        selection.ExtendRange(new PointD(2, 35));
        Assert.Equal(["w1", "w2", "w3"], selection.SelectedIds.Order());
    }

    [Fact]
    public void JoinModesAndClearSelectionMatchOverlayBehavior()
    {
        var selection = State(
            Block("w1", "one", 0, 0, 30, 18),
            Block("w2", "two", 0, 30, 30, 18),
            Block("w3", "three", 0, 60, 50, 18));
        selection.SelectAll(1);

        Assert.Equal("one two three", selection.JoinedText(ScreenTextJoinMode.Spaces));
        Assert.Equal("one\ntwo\nthree", selection.JoinedText(ScreenTextJoinMode.Lines));

        selection.ClearSelection();
        Assert.Empty(selection.SelectedIds);
        Assert.Null(selection.AnchorId);
    }

    [Fact]
    public void SortIsStableForNearlyAlignedWords()
    {
        // Each neighbour pair is within the old ±4 px tolerance but the ends are not, so a
        // tolerant comparer is intransitive and the result depended on the input order.
        ScreenTextBlock[] words =
        [
            Block("right", "Right", 100, 0, 40, 18),
            Block("middle", "Middle", 50, 3, 40, 18),
            Block("left", "Left", 0, 6, 40, 18),
            Block("next", "Next", 0, 40, 40, 18),
        ];

        foreach (var permutation in Permutations(words))
        {
            var state = new ScreenTextSelectionState(permutation);
            Assert.Equal(["left", "middle", "right", "next"], state.Blocks.Select(block => block.Id));
            Assert.Equal(
                "Left Middle Right\nNext",
                ScreenTextSelectionState.JoinedText(permutation, ScreenTextJoinMode.Lines));
        }
    }

    [Fact]
    public void ASelectionStaysInItsColumn()
    {
        var selection = State(
            Block("sidebar-1", "Create test environment", 20, 0, 180, 18),
            Block("1a", "Proceeding from the approved", 300, 0, 210, 18),
            Block("1b", "specification", 520, 0, 90, 18),
            Block("sidebar-2", "Gather enriched leads", 20, 30, 170, 18),
            Block("2", "first plan with exact files", 300, 30, 310, 18),
            Block("sidebar-3", "Build enriched lead CSV", 20, 60, 180, 18),
            Block("3", "changes", 300, 60, 70, 18));
        const string expected = "Proceeding from the approved specification\nfirst plan with exact files\nchanges";

        selection.SelectRange(new PointD(405, 9), new PointD(335, 69));
        Assert.Equal(expected, selection.SelectedText);

        selection.Select("1a");
        selection.Extend("3");
        Assert.Equal(expected, selection.SelectedText);

        selection.Select("1a");
        selection.ExtendRange(new PointD(355, 69));
        Assert.Equal(expected, selection.SelectedText);
    }

    [Fact]
    public void ASelectionRunsOnIntoTheNextParagraphButNotIntoTheTextBesideIt()
    {
        var selection = State(
            Block("title", "Title", 20, 0, 600, 18),
            Block("side", "Side", 20, 60, 100, 18),
            Block("intro", "Intro", 300, 60, 60, 18),
            Block("text", "text", 370, 60, 120, 18),
            Block("bar", "bar", 20, 120, 100, 18),
            Block("more", "More", 300, 120, 50, 18),
            Block("words", "words", 360, 120, 60, 18));

        selection.SelectRange(new PointD(310, 69), new PointD(320, 129));
        Assert.Equal("Intro text\nMore", selection.SelectedText);

        // Over the sidebar.
        selection.SelectRange(new PointD(310, 69), new PointD(60, 129));
        Assert.Equal("Intro text\nMore", selection.SelectedText);

        // From what stands above both.
        selection.Select("title");
        selection.Extend("words");
        Assert.Equal("Title\nIntro text\nMore words", selection.SelectedText);
    }

    /// <param name="menu">Just above the text, or further to the right.</param>
    [Theory, InlineData(250), InlineData(300)]
    public void ADragBesideTheTextMeansTheLineAtThatHeightNotALongerOneNextToIt(double menu)
    {
        var selection = State(
            Block("help", "Help", menu, 113, 26, 12),
            Block("1a", "Meet", 90, 131, 32, 15),
            Block("1b", "today", 130, 131, 64, 15),
            Block("2a", "Table", 90, 149, 40, 15),
            Block("2b", "reserved", 138, 149, 120, 15),
            Block("3a", "Bring", 90, 167, 40, 15),
            Block("3b", "tickets", 138, 167, 88, 15));
        const string everything = "Meet today\nTable reserved\nBring tickets";

        selection.SelectRange(new PointD(346, 175), new PointD(95, 138));
        Assert.Equal(everything, selection.SelectedText);

        selection.SelectRange(new PointD(95, 138), new PointD(700, 175));
        Assert.Equal(everything, selection.SelectedText);
    }

    [Fact]
    public void ADragTakesTheWordsUnderItsEndsInEitherDirection()
    {
        var selection = State(
            Block("before", "Before", 300, 0, 40, 18),
            Block("start", "selected beginning phrase", 350, 0, 200, 18),
            Block("first-trailing", "continues", 560, 0, 50, 18),
            Block("last-leading", "and finishes", 300, 30, 60, 18),
            Block("end", "inside this phrase", 370, 30, 200, 18),
            Block("after", "After", 580, 30, 40, 18));
        var (start, end) = (new PointD(351, 9), new PointD(569, 39));
        const string expected = "selected beginning phrase continues\nand finishes inside this phrase";

        selection.SelectRange(start, end);
        Assert.Equal(expected, selection.SelectedText);
        selection.SelectRange(end, start);
        Assert.Equal(expected, selection.SelectedText);
    }

    [Fact]
    public void WordsOfDifferentHeightsStayOnOneLine()
    {
        var mixed = State(Block("z", "small", 0, 10, 36, 12), Block("a", "Big", 40, 0, 40, 30));
        mixed.SelectAll(1);
        Assert.Equal("small Big", mixed.SelectedText);

        var uneven = State(
            Block("1a", "The", 300, 0, 40, 20),
            Block("1b", "updated app", 350, 11, 180, 20),
            Block("2a", "remains", 300, 40, 100, 20),
            Block("2b", "running", 410, 40, 100, 20));
        uneven.SelectRange(new PointD(320, 10), new PointD(460, 50));
        Assert.Equal("The updated app\nremains running", uneven.SelectedText);
    }

    [Fact]
    public void WordsOfOneRecognizedLineStayTogether()
    {
        // Two windows side by side, whose lines are not at the same height.
        var selection = State(
            Block("a", "world", 60, 6, 50, 14, lineId: "1"),
            Block("b", "hello", 0, 0, 50, 20, lineId: "1"),
            Block("c", "other", 200, 10, 50, 20, lineId: "2"),
            Block("d", "next", 0, 22, 40, 20, lineId: "3"));
        selection.SelectAll(1);
        Assert.Equal("hello world\nother\nnext", selection.SelectedText);
    }

    private static IEnumerable<ScreenTextBlock[]> Permutations(ScreenTextBlock[] items)
    {
        if (items.Length <= 1)
        {
            yield return items;
            yield break;
        }

        for (var index = 0; index < items.Length; index++)
        {
            var rest = items.Where((_, other) => other != index).ToArray();
            foreach (var tail in Permutations(rest))
            {
                yield return [items[index], .. tail];
            }
        }
    }

    private static ScreenTextSelectionState State(params ScreenTextBlock[] blocks) => new(blocks);

    private static ScreenTextBlock Block(
        string id,
        string text,
        double x,
        double y,
        double width,
        double height,
        ScreenTextSource source = ScreenTextSource.Ocr,
        uint displayId = 1,
        string? lineId = null) => new()
        {
            Id = id,
            Text = text,
            Bounds = new RectD(x, y, width, height),
            DisplayId = displayId,
            Source = source,
            LineId = lineId,
        };
}
