using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

internal static class AntigravityProject
{
    private const int MaxMetadata = 65536;
    private const int SqliteOk = 0;
    private const int SqliteRow = 100;
    private const int SqliteBlob = 4;
    private const int SqliteOpenReadOnlyUri = 0x01 | 0x40;
    private const string WorkspacePrefix = "file:///";
    private const string MetadataQuery =
        "SELECT data FROM trajectory_metadata_blob WHERE length(data) BETWEEN 1 AND 65536 LIMIT 1";
    private static readonly Encoding Utf8 = new UTF8Encoding(false, true);

    public static string Read(string dbPath)
    {
        if (Environment.OSVersion.Platform != PlatformID.Win32NT || !IsDrivePath(dbPath))
            return String.Empty;

        IntPtr db = IntPtr.Zero;
        IntPtr statement = IntPtr.Zero;
        try
        {
            // Build the URI from path segments so filenames cannot inject URI options.
            string path = dbPath.Replace('/', '\\');
            StringBuilder uri = new StringBuilder(WorkspacePrefix);
            uri.Append(path, 0, 2);
            foreach (string part in path.Substring(3).Split('\\'))
            {
                if (!IsWindowsSegment(part)) return String.Empty;
                uri.Append('/').Append(Uri.EscapeDataString(part));
            }
            if ((File.GetAttributes(path) & (FileAttributes.ReparsePoint | FileAttributes.Directory)) != 0)
                return String.Empty;
            uri.Append("?immutable=1&mode=ro");

            if (sqlite3_open_v2(Utf8.GetBytes(uri.ToString() + "\0"), out db,
                SqliteOpenReadOnlyUri, IntPtr.Zero) != SqliteOk || db == IntPtr.Zero ||
                sqlite3_prepare_v2(db, Utf8.GetBytes(MetadataQuery + "\0"), -1,
                    out statement, IntPtr.Zero) != SqliteOk || statement == IntPtr.Zero ||
                sqlite3_step(statement) != SqliteRow || sqlite3_column_type(statement, 0) != SqliteBlob)
                return String.Empty;

            int size = sqlite3_column_bytes(statement, 0);
            if (size < 1 || size > MaxMetadata) return String.Empty;
            IntPtr blob = sqlite3_column_blob(statement, 0);
            if (blob == IntPtr.Zero) return String.Empty;

            byte[] data = new byte[size];
            Marshal.Copy(blob, data, 0, size);
            return FromMetadata(data);
        }
        catch (IOException) { return String.Empty; }
        catch (UnauthorizedAccessException) { return String.Empty; }
        catch (System.Security.SecurityException) { return String.Empty; }
        catch (ArgumentException) { return String.Empty; }
        catch (NotSupportedException) { return String.Empty; }
        catch (UriFormatException) { return String.Empty; }
        catch (DllNotFoundException) { return String.Empty; }
        catch (EntryPointNotFoundException) { return String.Empty; }
        catch (BadImageFormatException) { return String.Empty; }
        finally
        {
            try { if (statement != IntPtr.Zero) sqlite3_finalize(statement); }
            finally { if (db != IntPtr.Zero) sqlite3_close(db); }
        }
    }

    public static string FromMetadata(byte[] data)
    {
        if (data == null || data.Length == 0 || data.Length > MaxMetadata) return String.Empty;
        int workspaceStart, workspaceEnd, uriStart, uriEnd;
        if (!ReadUniqueFieldOne(data, 0, data.Length, out workspaceStart, out workspaceEnd) ||
            !ReadUniqueFieldOne(data, workspaceStart, workspaceEnd, out uriStart, out uriEnd))
            return String.Empty;

        try { return DecodeWorkspaceUri(Utf8.GetString(data, uriStart, uriEnd - uriStart)); }
        catch (DecoderFallbackException) { return String.Empty; }
    }

    // Inspect only direct fields in the two expected messages. Unrelated length-delimited
    // bytes are opaque; a URI in one of them is never a workspace candidate.
    private static bool ReadUniqueFieldOne(byte[] data, int start, int end,
        out int fieldStart, out int fieldEnd)
    {
        fieldStart = fieldEnd = -1;
        int pos = start;
        while (pos < end)
        {
            ulong tag, value;
            if (!ReadVarint(data, ref pos, end, out tag) || tag < 8 || tag > UInt32.MaxValue)
                return false;
            int wire = (int)(tag & 7);
            bool isFieldOne = (tag >> 3) == 1;
            if (isFieldOne && (wire != 2 || fieldStart != -1)) return false;
            switch (wire)
            {
                case 0:
                    if (!ReadVarint(data, ref pos, end, out value)) return false;
                    break;
                case 1:
                    if (end - pos < 8) return false;
                    pos += 8;
                    break;
                case 2:
                    if (!ReadVarint(data, ref pos, end, out value) || value > (ulong)(end - pos))
                        return false;
                    if (isFieldOne)
                    {
                        fieldStart = pos;
                        fieldEnd = pos + (int)value;
                    }
                    pos += (int)value;
                    break;
                case 5:
                    if (end - pos < 4) return false;
                    pos += 4;
                    break;
                default:
                    return false;
            }
        }
        return fieldStart >= 0 && fieldEnd > fieldStart;
    }

    private static bool ReadVarint(byte[] data, ref int pos, int end, out ulong value)
    {
        value = 0;
        for (int i = 0; i < 10 && pos < end; i++)
        {
            byte b = data[pos++];
            if (i == 9 && b > 1) return false;
            value |= (ulong)(b & 127) << (7 * i);
            if ((b & 128) == 0) return i == 0 || b != 0;
        }
        return false;
    }

    private static string DecodeWorkspaceUri(string uri)
    {
        if (!uri.StartsWith(WorkspacePrefix, StringComparison.OrdinalIgnoreCase) ||
            uri.IndexOfAny(new[] { '?', '#', '\\' }) >= 0)
            return String.Empty;

        string[] parts = uri.Substring(WorkspacePrefix.Length).Split('/');
        string drive = DecodeSegment(parts[0]);
        if (drive == null || drive.Length != 2 || !IsAsciiLetter(drive[0]) || drive[1] != ':')
            return String.Empty;
        if (parts.Length < 2) return String.Empty;

        StringBuilder path = new StringBuilder(drive).Append('\\');
        for (int i = 1; i < parts.Length; i++)
        {
            if (i == parts.Length - 1 && parts[i].Length == 0) break;
            string part = DecodeSegment(parts[i]);
            if (!IsWindowsSegment(part)) return String.Empty;
            if (i > 1) path.Append('\\');
            path.Append(part);
        }
        return path.ToString();
    }

    private static string DecodeSegment(string value)
    {
        if (value.IndexOf('%') < 0) return value;
        StringBuilder decoded = new StringBuilder(value.Length);
        byte[] escapes = new byte[value.Length / 3];
        int pos = 0;
        while (pos < value.Length)
        {
            if (value[pos] != '%')
            {
                decoded.Append(value[pos++]);
                continue;
            }
            int count = 0;
            while (pos < value.Length && value[pos] == '%')
            {
                if (value.Length - pos < 3) return null;
                int hi = Hex(value[pos + 1]), lo = Hex(value[pos + 2]);
                if (hi < 0 || lo < 0) return null;
                escapes[count++] = (byte)((hi << 4) | lo);
                pos += 3;
            }
            decoded.Append(Utf8.GetString(escapes, 0, count));
        }
        return decoded.ToString();
    }

    private static bool IsDrivePath(string path)
    {
        return !String.IsNullOrEmpty(path) && path.Length >= 3 && IsAsciiLetter(path[0]) &&
            path[1] == ':' && (path[2] == '\\' || path[2] == '/');
    }

    private static bool IsAsciiLetter(char c)
    {
        return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z');
    }

    private static int Hex(char c)
    {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        return -1;
    }

    private static bool IsWindowsSegment(string part)
    {
        if (String.IsNullOrEmpty(part) || part.EndsWith(".", StringComparison.Ordinal) ||
            part.EndsWith(" ", StringComparison.Ordinal)) return false;
        foreach (char c in part)
            if (Char.IsControl(c) || "<>:\"/\\|?*".IndexOf(c) >= 0) return false;

        int dot = part.IndexOf('.');
        string stem = (dot < 0 ? part : part.Substring(0, dot)).TrimEnd(' ').ToUpperInvariant();
        if (stem == "CON" || stem == "PRN" || stem == "AUX" || stem == "NUL" ||
            stem == "CONIN$" || stem == "CONOUT$") return false;
        if (stem.Length == 4 && (stem.StartsWith("COM", StringComparison.Ordinal) ||
            stem.StartsWith("LPT", StringComparison.Ordinal)) && "123456789\u00b9\u00b2\u00b3".IndexOf(stem[3]) >= 0)
            return false;
        return true;
    }

    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern int sqlite3_open_v2(byte[] filename, out IntPtr db, int flags, IntPtr vfs);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int size, out IntPtr statement, IntPtr tail);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern int sqlite3_step(IntPtr statement);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern int sqlite3_column_type(IntPtr statement, int column);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern int sqlite3_column_bytes(IntPtr statement, int column);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern IntPtr sqlite3_column_blob(IntPtr statement, int column);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern int sqlite3_finalize(IntPtr statement);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern int sqlite3_close(IntPtr db);
}
