using System.Security.Cryptography;
using System.Text;

namespace MusicoWindows.Core;

/// <summary>
/// Protects sensitive persisted secrets (cookies, proxy URLs, auth tokens) with Windows DPAPI
/// using a <c>"dpapi:"</c> Base64 prefix. Idempotent on protect; backward-compatible with legacy
/// plaintext values on unprotect; fails closed (<c>null</c>) on corrupted or undecryptable DPAPI blobs.
/// </summary>
public static class SecretProtector
{
    public const string Prefix = "dpapi:";

    /// <summary>Test-only hook for deterministic DPAPI roundtrip verification on non-Windows hosts.</summary>
    internal static Func<byte[], byte[]>? ProtectOverride { get; set; }

    /// <summary>Test-only hook for deterministic DPAPI roundtrip verification on non-Windows hosts.</summary>
    internal static Func<byte[], byte[]>? UnprotectOverride { get; set; }

    public static string? Protect(string? value)
    {
        if (string.IsNullOrEmpty(value))
        {
            return value;
        }

        if (value.StartsWith(Prefix, StringComparison.Ordinal))
        {
            return value;
        }

        var hook = ProtectOverride;
        if (hook is not null)
        {
            byte[] plain = Encoding.UTF8.GetBytes(value);
            byte[] cipher = hook(plain);
            return Prefix + Convert.ToBase64String(cipher);
        }

        if (OperatingSystem.IsWindows())
        {
            byte[] plain = Encoding.UTF8.GetBytes(value);
            byte[] cipher = ProtectedData.Protect(plain, optionalEntropy: null, scope: DataProtectionScope.CurrentUser);
            return Prefix + Convert.ToBase64String(cipher);
        }

        return value;
    }

    public static string? Unprotect(string? value)
    {
        if (string.IsNullOrEmpty(value))
        {
            return value;
        }

        if (!value.StartsWith(Prefix, StringComparison.Ordinal))
        {
            return value;
        }

        string base64 = value[Prefix.Length..];
        if (string.IsNullOrWhiteSpace(base64))
        {
            return null;
        }

        byte[] cipher;
        try
        {
            cipher = Convert.FromBase64String(base64);
        }
        catch (FormatException)
        {
            return null;
        }

        var hook = UnprotectOverride;
        if (hook is not null)
        {
            try
            {
                byte[] plain = hook(cipher);
                return Encoding.UTF8.GetString(plain);
            }
            catch
            {
                return null;
            }
        }

        if (OperatingSystem.IsWindows())
        {
            try
            {
                byte[] plain = ProtectedData.Unprotect(cipher, optionalEntropy: null, scope: DataProtectionScope.CurrentUser);
                return Encoding.UTF8.GetString(plain);
            }
            catch
            {
                return null;
            }
        }

        return null;
    }
}
