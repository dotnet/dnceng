using System;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;
using AwesomeAssertions;
using Microsoft.DncEng.CommandLineLib;
using Microsoft.DncEng.SecretManager.SecretTypes;
using Moq;
using NUnit.Framework;

namespace Microsoft.DncEng.SecretManager.Tests;

[TestFixture]
public class HelixAccessTokenTests
{
    // Synthetic format-only fixture: 52 random-data characters, metadata, reserved data, signature, checksum.
    private static readonly string Secret = new string('a', 52) + "JQQJ99CL" + new string('A', 16) + "dnhp0123";

    [TestCase("0")]
    [TestCase("1")]
    [TestCase("2147483647")]
    [TestCase("0001")]
    public void ValidateToken_AcceptsVersionTwoTokens(string tokenId)
    {
        ValidateToken($"dnp2.{tokenId}.{Secret}").Should().BeTrue();
    }

    [TestCase("")]
    [TestCase("-1")]
    [TestCase("+1")]
    [TestCase("2147483648")]
    [TestCase("999999999999999999999999")]
    [TestCase("1.0")]
    [TestCase(" 1")]
    [TestCase("1 ")]
    [TestCase("\u0661")]
    public void ValidateToken_RejectsInvalidTokenIds(string tokenId)
    {
        ValidateToken($"dnp2.{tokenId}.{Secret}").Should().BeFalse();
    }

    [TestCaseSource(nameof(InvalidVersionTwoTokens))]
    public void ValidateToken_RejectsMalformedVersionTwoTokens(string token)
    {
        ValidateToken(token).Should().BeFalse();
    }

    [TestCase("abcdefghijklmnopqrstuvwx", true)]
    [TestCase("abcdefghijklmnopqrstuvwxyz0123456789_-", true)]
    [TestCase("abcdefghijklmnopqrstuvw", false)]
    [TestCase("abcdefghijklmnopqrstuvw+", false)]
    [TestCase("abcdefghijklmnopqrstuvw/", false)]
    [TestCase("abcdefghijklmnopqrstuvw=", false)]
    [TestCase("abcdefghijklmnopqrstuvwx\n", false)]
    [TestCase("", false)]
    [TestCase(null, false)]
    public void ValidateToken_ValidatesLegacyTokens(string token, bool expected)
    {
        ValidateToken(token).Should().Be(expected);
    }

    [TestCase(0)]
    [TestCase(2)]
    public async Task RotateValues_SchedulesRotationBeforeEstimatedExpiration(int entryDelayHours)
    {
        var startedOn = new DateTimeOffset(2026, 12, 11, 12, 0, 0, TimeSpan.Zero);
        var now = startedOn;
        var clock = new Mock<ISystemClock>();
        clock.SetupGet(c => c.UtcNow).Returns(() => now);
        var console = new Mock<IConsole>();
        console.SetupGet(c => c.IsInteractive).Returns(true);
        console.Setup(c => c.PromptAsync("Enter Helix Access Token: "))
            .Returns(() =>
            {
                now = startedOn.AddHours(entryDelayHours);
                return Task.FromResult($"dnp2.1.{Secret}");
            });
        var token = new HelixAccessToken(clock.Object, console.Object);

        var values = await token.RotateValues(
            new GenericAccessToken.Parameters { Environment = "production" },
            null,
            CancellationToken.None);

        values.Should().ContainSingle();
        values[0].ExpiresOn.Should().Be(startedOn.AddDays(90));
        values[0].NextRotationOn.Should().Be(startedOn.AddDays(75));
        console.Verify(c => c.PromptAsync("Enter Helix Access Token: "), Times.Once);
        console.Verify(c => c.PromptAsync("Enter Helix Access Token expiration: "), Times.Never);
    }

    private static IEnumerable<string> InvalidVersionTwoTokens()
    {
        string token = $"dnp2.1.{Secret}";
        yield return token.Replace("dnp2.", "DNP2.");
        yield return token.Replace("dnp2.", "dnp3.");
        yield return $"dnp2.1{Secret}";
        yield return "dnp2.1.";
        yield return token[..^1];
        yield return token + "a";
        yield return token + ".extra";
        yield return token + "\n";
        yield return " " + token;
        yield return token + " ";
        yield return token.Replace("JQQJ", "JQQK");
        yield return token.Replace("99CL", "99CM");
        yield return token.Replace("dnhp", "DNHP");
        yield return token.Replace("dnhp", "abcd");
        foreach (char invalidCharacter in new[] { '+', '/', '_', '-', '=', '.', '\n' })
        {
            yield return $"dnp2.1.{invalidCharacter}{Secret[1..]}";
            yield return token[..^1] + invalidCharacter;
        }
    }

    private static bool ValidateToken(string token)
    {
        return new TestableHelixAccessToken().TestValidateToken(token);
    }

    private class TestableHelixAccessToken : HelixAccessToken
    {
        public TestableHelixAccessToken()
            : base(new Mock<ISystemClock>().Object, new Mock<IConsole>().Object)
        {
        }

        public bool TestValidateToken(string token) => ValidateToken(token);
    }
}
