using LazySend.Core;

namespace LazySend.Core.Tests;

public class DeviceTextTests
{
    [Theory]
    [InlineData("iOS", "iPhone")]
    [InlineData(" IPAD ", "iPad")]
    [InlineData("android", "Android")]
    [InlineData("windows", "Windows")]
    [InlineData("macOS", "Mac")]
    [InlineData("<script>", "")]
    public void TheQuestionShowsOnlyAKnownType(string platform, string shown)
    {
        string text = DeviceText.ApprovalText(new PairRequest("t", "id123456", "Ada", platform, "1"), "123456");

        Assert.Contains("\"Ada\"", text);
        if (shown.Length > 0) Assert.Contains($"({shown})", text);
        else Assert.DoesNotContain("(", text);
        Assert.Contains("123 456", text);
    }

    [Fact]
    public void AnEightThousandCharacterTypeIsNeverShown()
    {
        string text = DeviceText.ApprovalText(new PairRequest("t", "id123456", "Ada", new string('x', 8000), "1"), "123456");

        Assert.True(text.Length < 400);
    }

    [Fact]
    public void ANameLosesItsControlCharactersAndIsCutToItsLimit()
    {
        Assert.Equal("Ada", DeviceText.CleanName("  A\u0007da\u0085 "));
        Assert.Equal(PairRequest.MaxNameBytes, System.Text.Encoding.UTF8.GetByteCount(DeviceText.CleanName(new string('a', 500))));
        Assert.Equal("", DeviceText.CleanName(null));
    }
}
