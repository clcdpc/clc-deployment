// Shared by the PowerShell module, the companion and the package build task.
using System;
using System.Text.RegularExpressions;

namespace Clc.Deployment.Contracts
{
#if CLC_MODULE
    public
#else
    internal
#endif
    sealed class ReleaseTag
    {
        private static readonly Regex Pattern = new Regex(
            @"\Av(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]{0,3})(?:-(dev|beta|rc)\.([1-9][0-9]{0,3}))?\z",
            RegexOptions.CultureInvariant);

        private ReleaseTag(string tag, string channel, long sequence)
        {
            ReleaseId = tag.Replace('.', '-');
            Channel = channel;
            Sequence = sequence;
        }

        public string ReleaseId { get; }
        public string Channel { get; }
        public long Sequence { get; }

        public string Target(string applicationId) => TargetForChannel(applicationId, Channel);

        public static string TargetForChannel(string applicationId, string channel) =>
            channel == "ArtifactOnly" ? "" : applicationId + "-" + channel.ToLowerInvariant();

        public static ReleaseTag Parse(string tag)
        {
            var match = Pattern.Match(tag);
            if (!match.Success || match.Groups[5].Value == "9999") { throw new FormatException("Invalid deployment tag."); }
            var kind = match.Groups[4].Value;
            var channel = kind == "dev" ? "DEV" : kind == "" ? "Production" : "ArtifactOnly";
            long sequence = 0;
            foreach (int index in new[] { 1, 2, 3, 5 })
            {
                var part = match.Groups[index];
                sequence = sequence * 10000 + (part.Success ? int.Parse(part.Value, System.Globalization.CultureInfo.InvariantCulture) : 9999);
            }
            return new ReleaseTag(tag, channel, sequence);
        }
    }

#if !CLC_MODULE && !NET10_0_OR_GREATER
    // Compiled only by RoslynCodeTaskFactory. No build framework dependency at runtime.
    public sealed class ValidateClcIdentity : Microsoft.Build.Utilities.Task
    {
        public string ApplicationId { get; set; }
        public string Expected { get; set; }
        public string Kind { get; set; }
        public string Commit { get; set; }
        public string ReleaseId { get; set; }
        public string Tag { get; set; }
        public string TargetId { get; set; }
        public bool Strict { get; set; }

        public override bool Execute()
        {
            if (!Regex.IsMatch(ApplicationId ?? "", @"\A[a-z0-9][a-z0-9-]{0,63}\z") ||
                (!string.IsNullOrEmpty(Expected) && Expected != ApplicationId))
            {
                Log.LogError("CLC application ID is invalid or differs from the consumer configuration.");
                return false;
            }
            if (Kind == "Synthetic" && ReleaseId == "synthetic-local" && Commit == new string('0', 40)
                && string.IsNullOrEmpty(Tag) && string.IsNullOrEmpty(TargetId)) { return true; }
            if (Kind != "Release" || !Regex.IsMatch(Commit ?? "", @"\A[0-9a-f]{40}\z") || Commit == new string('0', 40) ||
                !Regex.IsMatch(ReleaseId ?? "", @"\A[a-z0-9][a-z0-9-]{0,63}\z") || ReleaseId.StartsWith("synthetic-", StringComparison.Ordinal))
            {
                Log.LogError("CLC requires explicit Release identity, a release ID and a nonzero lowercase source SHA, or a local Synthetic build.");
                return false;
            }
            if (!Strict && string.IsNullOrEmpty(Tag) && string.IsNullOrEmpty(TargetId)) { return true; }
            try
            {
                var parsed = ReleaseTag.Parse(Tag ?? "");
                if (parsed.ReleaseId == ReleaseId && parsed.Target(ApplicationId) == (TargetId ?? "") &&
                    parsed.Target(ApplicationId).Length <= 64) { return true; }
            }
            catch (FormatException) { }
            Log.LogError("CLC release tag, release ID and deployment target must agree.");
            return false;
        }
    }
#endif
}
