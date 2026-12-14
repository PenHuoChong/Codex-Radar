using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Runtime.Serialization.Json;
using System.Text;
using System.Text.RegularExpressions;
using System.Xml;

// This adapter is opt-in. Never search Codex, auth files, the process list or network.
public sealed class AgBoundary
{
    internal sealed class Source
    {
        internal string Path, Platform, Session, Directory, Id;
        internal long Length, Created, Modified;
    }
    internal readonly Dictionary<string, Source> Files = new Dictionary<string, Source>(StringComparer.OrdinalIgnoreCase);
    public DateTimeOffset At { get; internal set; }
    public int FileCount { get { return Files.Count; } }
    public int Failures { get; internal set; }

    // A live quota read cannot be paired with local costs if a transcript
    // moved while the CLI was taking the snapshot. Never compare just counts.
    public bool SameFiles(AgBoundary other)
    {
        if (other == null || Failures != 0 || other.Failures != 0 || FileCount != other.FileCount) return false;
        foreach (var pair in Files)
        {
            Source a = pair.Value, b;
            if (!other.Files.TryGetValue(pair.Key, out b) || a.Path != b.Path ||
                a.Created != b.Created || a.Modified != b.Modified || a.Length != b.Length) return false;
        }
        return true;
    }

    internal static bool Safe(string path)
    {
        return (File.GetAttributes(path) & FileAttributes.ReparsePoint) == 0;
    }

    public static AgBoundary Capture(string root)
    {
        var b = new AgBoundary();
        root = Path.GetFullPath(root);
        if (System.IO.Directory.Exists(root) && !Safe(root)) throw new IOException("Unsafe source directory");
        foreach (string platform in new [] {"App", "IDE", "CLI"})
        {
            string dir = Path.Combine(root, "antigravity" + (platform == "App" ? "" : "-" + platform.ToLowerInvariant()));
            string brain = Path.Combine(dir,"brain");
            try
            {
                if (!System.IO.Directory.Exists(dir) || !Safe(dir) || !System.IO.Directory.Exists(brain) || !Safe(brain)) continue;
                foreach (string folder in System.IO.Directory.EnumerateDirectories(brain))
                {
                    Guid guid;
                    string id = Path.GetFileName(folder);
                    if (!Guid.TryParseExact(id,"D", out guid)) continue;
                    try
                    {
                        string system = Path.Combine(folder,".system_generated");
                        string logs = Path.Combine(system,"logs");
                        if (!Safe(folder) || !System.IO.Directory.Exists(system) || !Safe(system) ||
                            !System.IO.Directory.Exists(logs) || !Safe(logs)) continue;
                        // Compact and full transcripts are mirrors, not two streams.
                        string path = Path.Combine(logs,"transcript.jsonl");
                        if (!File.Exists(path)) path = Path.Combine(logs,"transcript_full.jsonl");
                        var fi = new FileInfo(path);
                        if (!fi.Exists || !Safe(path)) continue;
                        string session = platform + " / " + id;
                        b.Files.Add(session, new Source { Path=path, Platform=platform, Session=session,
                            Directory=dir, Id=id, Length=fi.Length, Created=fi.CreationTimeUtc.Ticks, Modified=fi.LastWriteTimeUtc.Ticks });
                    }
                    catch (IOException) { b.Failures++; }
                    catch (UnauthorizedAccessException) { b.Failures++; }
                }
            }
            catch (IOException) { b.Failures++; }
            catch (UnauthorizedAccessException) { b.Failures++; }
        }
        b.At = DateTimeOffset.Now;
        return b;
    }
}

public sealed class AgRate
{
    public double Input, Cached, Output;
    public long LongThreshold;
    public double LongInput, LongCached, LongOutput;
    public DateTimeOffset RegularFrom;
    public double RegularInput, RegularCached, RegularOutput;
}

public sealed class AgTotals
{
    public string Model;
    public long Calls, Cached, Uncached, Output, Tools, PricedCalls;
    public long Total { get { return Cached + Uncached + Output; } }
    public bool PricingComplete { get { return PricedCalls == Calls; } }
    public bool CacheComplete = true;
    public double Cost;
    internal void Add(AgEvent e, AgRate r)
    {
        checked {
            Calls++; Tools+=e.Tools; Cached+=e.Cached; Uncached+=e.Input+e.Write; Output+=e.Output;
            CacheComplete &= e.HasCache;
            if (r == null) return;
            bool large = r.LongThreshold > 0 && e.Input+e.Write+e.Cached > r.LongThreshold;
            bool regular = r.RegularFrom != default(DateTimeOffset) && e.Time >= r.RegularFrom;
            double input = large ? r.LongInput : regular ? r.RegularInput : r.Input;
            double cached = large ? r.LongCached : regular ? r.RegularCached : r.Cached;
            double output = large ? r.LongOutput : regular ? r.RegularOutput : r.Output;
            // A cache write is input; these logs do not establish a retention tier.
            Cost += ((e.Input+e.Write)*input + e.Cached*cached + e.Output*output)/1000000.0;
            PricedCalls++;
        }
    }
}

internal sealed class AgEvent
{
    internal long Step=-1, Input=-1, Cached, Output=-1, Write, Tools;
    internal bool HasCache;
    internal string Model="(unknown)";
    internal DateTimeOffset Time;
}

public sealed class AgUsage
{
    public AgTotals Total = new AgTotals { Model="Total" };
    public AgTotals[] Models;
    public string[] Projects, Sessions, ModelNames;
    public DateTimeOffset StartedAt, EndedAt;
    public int FileCount, Skipped, MissingModel, MissingCache, UnknownPrices, Writes;
    private static readonly Regex ModelId = new Regex(@"^[a-zA-Z0-9][a-zA-Z0-9._:/() +\-]{0,127}$", RegexOptions.CultureInvariant);
    private const int MaxLine = 16*1024*1024;

    private static long Integer(XmlDictionaryReader reader)
    {
        long number;
        if (reader.GetAttribute("type")!="number" || !long.TryParse(reader.ReadElementContentAsString(),
            NumberStyles.None,CultureInfo.InvariantCulture,out number) || number < 0 || number > 1000000000000L)
            throw new FormatException();
        return number;
    }
    private static string Text(XmlDictionaryReader reader)
    {
        if(reader.GetAttribute("type")!="string") throw new FormatException();
        string s=reader.ReadElementContentAsString();
        if(s.Length>128) throw new FormatException();
        return s;
    }
    private static AgEvent Parse(byte[] line, int length)
    {
        int offset=length>=3 && line[0]==239 && line[1]==187 && line[2]==191 ? 3 : 0;
        using(var reader=JsonReaderWriterFactory.CreateJsonReader(line,offset,length-offset,Encoding.UTF8,
            new XmlDictionaryReaderQuotas {MaxDepth=96, MaxStringContentLength=MaxLine, MaxArrayLength=MaxLine},null))
        {
            var e=new AgEvent();
            string kind=null, status=null;
            var seen=new HashSet<string>(StringComparer.Ordinal);
            reader.MoveToContent();
            if (reader.GetAttribute("type")!="object") throw new FormatException();
            reader.ReadStartElement();
            while(reader.MoveToContent()==XmlNodeType.Element)
            {
                string name=reader.LocalName;
                if (!seen.Add(name)) throw new FormatException();
                if (reader.GetAttribute("type")=="null") {reader.Skip();continue;}
                switch (name)
                {
                    case "type": kind=Text(reader); break;
                    case "status": status=Text(reader); break;
                    case "model":
                        string model=Text(reader);
                        if(ModelId.IsMatch(model)) e.Model=model;
                        break;
                    case "created_at":
                        e.Time=DateTimeOffset.Parse(Text(reader),CultureInfo.InvariantCulture,DateTimeStyles.AssumeUniversal);
                        break;
                    case "step_index": e.Step=Integer(reader); break;
                    case "input_tokens": e.Input=Integer(reader); break;
                    case "output_tokens": e.Output=Integer(reader); break;
                    case "cache_read_tokens": e.Cached=Integer(reader);e.HasCache=true;break;
                    case "cache_creation_input_tokens":
                    case "cache_write_tokens":
                    case "cache_creation_tokens":
                        long write=Integer(reader);
                        if (e.Write!=0 && write!=e.Write) throw new FormatException();
                        e.Write=write;break;
                    case "tool_calls":
                        if (reader.GetAttribute("type")!="array") {reader.Skip();break;}
                        reader.ReadStartElement();
                        while (reader.MoveToContent()==XmlNodeType.Element)
                        {
                            if(reader.GetAttribute("type")=="object") e.Tools++;
                            reader.Skip();
                        }
                        reader.ReadEndElement();
                        break;
                    default: reader.Skip();break; // Never retain prompts, output, paths or tool arguments.
                }
            }
            reader.ReadEndElement();
            if(reader.MoveToContent()!=XmlNodeType.None) throw new FormatException();
            if(e.Input<0 && e.Output<0 && !e.HasCache && e.Write==0) return null;
            if(kind!="PLANNER_RESPONSE" && kind!="CHECKPOINT")throw new FormatException();
            if(status!="DONE" || e.Step<0 || e.Input<0 || e.Output<0 || e.Time==default(DateTimeOffset))throw new FormatException();
            if(e.Input+e.Output+e.Cached+e.Write==0)return null;
            return e;
        }
    }

    private sealed class Slice
    {
        internal long Created, Modified, End, Start;
        internal int Invalid;
        internal Dictionary<long,AgEvent> Events = new Dictionary<long,AgEvent>();
    }

    // Bounded, metadata-only, process-local cache. No private file is created.
    private static readonly Dictionary<string,Slice> Cache = new Dictionary<string,Slice>(StringComparer.OrdinalIgnoreCase);
    private static int records;
    public static void ClearCache() { lock(Cache) { Cache.Clear(); records=0; } }

    private static Slice ReadSlice(AgBoundary.Source src,long start)
    {
        var info=new FileInfo(src.Path);
        if(!info.Exists || info.Length<src.Length || info.CreationTimeUtc.Ticks!=src.Created ||
            (info.Length==src.Length && info.LastWriteTimeUtc.Ticks!=src.Modified) || !AgBoundary.Safe(src.Path))
            throw new IOException();
        Slice prev;
        lock(Cache)
        {
            if(Cache.TryGetValue(src.Path,out prev) && prev.Created==src.Created &&
                prev.Modified==src.Modified && prev.Start==start && prev.End==src.Length) return prev;
        }
        var slice=new Slice{Created=src.Created,Modified=src.Modified,Start=start,End=src.Length};
        using(var file=new FileStream(src.Path,FileMode.Open,FileAccess.Read,FileShare.ReadWrite|FileShare.Delete,65536,FileOptions.SequentialScan))
        using(var bytes=new MemoryStream())
        {
            bool incomplete=false, oversized=false;
            if(start>0) { file.Position=start-1; incomplete=file.ReadByte()!=10; }
            long remaining=src.Length-start;
            byte[] buffer=new byte[65536];
            while(remaining>0)
            {
                int n=file.Read(buffer,0,(int)Math.Min(remaining,buffer.Length));
                if(n==0) throw new EndOfStreamException();
                remaining-=n;
                for(int pos=0;pos<n;)
                {
                    int lf=Array.IndexOf(buffer,(byte)10,pos,n-pos);
                    int count=(lf<0?n:lf)-pos;
                    if(bytes.Length+count>MaxLine) oversized=true;
                    if(!oversized && !incomplete) bytes.Write(buffer,pos,count);
                    if(lf<0)break;
                    if(oversized) slice.Invalid++;
                    if(!incomplete && !oversized && bytes.Length>0)
                    {
                        try
                        {
                            AgEvent e=Parse(bytes.GetBuffer(),(int)bytes.Length);
                            if(e!=null)
                            {
                                AgEvent first;
                                if (!slice.Events.TryGetValue(e.Step,out first)) slice.Events.Add(e.Step,e);
                                else if (first.Model!=e.Model || first.Input!=e.Input || first.Output!=e.Output ||
                                    first.Cached!=e.Cached || first.Write!=e.Write || first.Time!=e.Time) slice.Invalid++;
                            }
                        }
                        catch(XmlException) {slice.Invalid++;}
                        catch(FormatException) {slice.Invalid++;}
                        catch(ArgumentException) {slice.Invalid++;}
                        catch(System.Runtime.Serialization.SerializationException) {slice.Invalid++;}
                    }
                    bytes.SetLength(0); incomplete=oversized=false;pos=lf+1;
                }
            }
            // A half-written final record cannot be committed by this snapshot.
            if(bytes.Length!=0 || oversized) slice.Invalid++;
        }
        info.Refresh();
        if(!info.Exists || info.Length<src.Length || info.CreationTimeUtc.Ticks!=src.Created ||
            (info.Length==src.Length && info.LastWriteTimeUtc.Ticks!=src.Modified)) throw new IOException();
        lock(Cache)
        {
            if(Cache.TryGetValue(src.Path,out prev)){records-=prev.Events.Count;Cache.Remove(src.Path);}
            if(Cache.Count>=1024 || records+slice.Events.Count>50000)ClearCache();
            if(slice.Events.Count<=50000){Cache.Add(src.Path,slice);records+=slice.Events.Count;}
        }
        return slice;
    }

    private static string ProjectFor(AgBoundary.Source src)
    {
        string dir=Path.Combine(src.Directory,"conversations");
        string db=Path.Combine(dir,src.Id+".db");
        try
        {
            if(Directory.Exists(dir) && AgBoundary.Safe(dir) && File.Exists(db) && AgBoundary.Safe(db))
            {
                string name=AntigravityProject.Read(db);
                if(!String.IsNullOrWhiteSpace(name)) return name;
            }
        }
        catch(IOException){}
        catch(UnauthorizedAccessException){}
        return "(unknown)";
    }

    public static AgUsage Query(AgBoundary baseline, AgBoundary end, DateTimeOffset from, DateTimeOffset until,
        string platform, string model, string project, string session, Dictionary<string,AgRate> prices)
    {
        var result=new AgUsage {StartedAt=from,EndedAt=until,Skipped=end.Failures};
        var models=new SortedDictionary<string,AgTotals>(StringComparer.OrdinalIgnoreCase);
        var projects=new SortedSet<string>(StringComparer.OrdinalIgnoreCase);
        var sessions=new SortedSet<string>(StringComparer.OrdinalIgnoreCase);
        var names=new SortedSet<string>(StringComparer.OrdinalIgnoreCase);
        if(baseline!=null)
        {
            foreach(string key in baseline.Files.Keys)if(!end.Files.ContainsKey(key))result.Skipped++;
        }
        foreach(var src in end.Files.Values)
        {
            if(!String.IsNullOrEmpty(platform) && platform!=src.Platform) continue;
            long start=0;
            AgBoundary.Source prior;
            if(baseline!=null && baseline.Files.TryGetValue(src.Session,out prior))
            {
                if(prior.Path!=src.Path || prior.Created!=src.Created || prior.Length>src.Length ||
                    (prior.Length==src.Length && prior.Modified!=src.Modified))
                {result.Skipped++;continue;}
                start=prior.Length;
            }
            if(start==src.Length || (baseline==null && src.Modified<from.UtcDateTime.Ticks)) continue;
            Slice slice;
            try {slice=ReadSlice(src,start);}
            catch(IOException){result.Skipped++;continue;}
            catch(UnauthorizedAccessException){result.Skipped++;continue;}
            result.FileCount++;
            result.Skipped+=slice.Invalid;
            string workspace=null;
            foreach(AgEvent e in slice.Events.Values)
            {
                if(baseline==null && (e.Time<from || e.Time>=until)) continue;
                // Measurement uses frozen byte positions. A step can be timestamped before
                // completion, and the host clock and event timestamp can share the same tick.
                if(baseline!=null && !baseline.Files.ContainsKey(src.Session) &&
                    e.Time < from.AddTicks(-(from.Ticks % TimeSpan.TicksPerSecond)))continue;
                if(workspace==null) workspace=ProjectFor(src);
                projects.Add(workspace);
                if(!String.IsNullOrEmpty(project) && project!=workspace)continue;
                sessions.Add(src.Session);
                if(!String.IsNullOrEmpty(session) && session!=src.Session)continue;
                names.Add(e.Model);
                if(!String.IsNullOrEmpty(model) && !String.Equals(model,e.Model,StringComparison.OrdinalIgnoreCase)) continue;
                AgTotals bucket;
                if(!models.TryGetValue(e.Model,out bucket))models.Add(e.Model,bucket=new AgTotals{Model=e.Model});
                AgRate price;
                if(!prices.TryGetValue(e.Model,out price))
                {
                    if(e.Model=="(unknown)")result.MissingModel++;else result.UnknownPrices++;
                }
                if(!e.HasCache)result.MissingCache++;
                if(e.Write>0)result.Writes++;
                result.Total.Add(e,price);
                bucket.Add(e,price);
            }
        }
        result.Models=new List<AgTotals>(models.Values).ToArray();
        result.Projects=new List<string>(projects).ToArray();
        result.Sessions=new List<string>(sessions).ToArray();
        result.ModelNames=new List<string>(names).ToArray();
        return result;
    }
}
