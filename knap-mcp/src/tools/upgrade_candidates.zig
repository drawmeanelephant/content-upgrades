//! `knap-mcp upgrade-candidates` — map extensible source-audit findings
//! into a human-reviewable transformation worklist (#416). This is a
//! consumer boundary, not a second audit engine: detection, occurrence
//! grouping, exception evaluation and provenance belong to
//! boris-content-audit. Here those facts are parsed as evidence, copied
//! into candidates with their exact spans, and constrained by the existing
//! collection policy. The command is offline and read-only; it never
//! inspects the source tree, calls a model, or rewrites a record.

const std = @import("std");
const Ctx = @import("../ctx.zig").Ctx;
const density = @import("../density.zig");
const policy = @import("../policy.zig");

const Value = std.json.Value;
const S = std.json.Stringify;

pub const findings_format = "boris-content-audit-findings";
pub const occurrences_format = "boris-content-audit-occurrence-groups";
pub const schema_version = 1;
pub const output_schema = "knap-upgrade-worklist/1";
pub const max_artifact_bytes = 64 * 1024 * 1024;

const max_findings = 100_000;
const max_occurrences_per_finding = 100_000;

const Kind = enum {
    review_repeated_boilerplate,
    reconcile_companion_divergence,
};

const RuleView = struct {
    id: ?[]const u8 = null,
    module: ?[]const u8 = null,
    digest: ?[]const u8 = null,
    rationale: ?[]const u8 = null,
    blocking_intent: ?[]const u8 = null,
};

const OccurrenceGroup = struct {
    finding_id: []const u8,
    occurrences: []const Value,
    population: ?Value = null,
    matched: bool = false,
};

const PolicyMatch = struct {
    path: []const u8,
    content_path: []const u8,
    collection: *const policy.Collection,
};

const Candidate = struct {
    id: []const u8,
    kind: Kind,
    title: []const u8,
    finding_id: []const u8,
    rule_id: ?[]const u8,
    rule_digest: ?[]const u8,
    module: ?[]const u8,
    evidence_class: ?[]const u8,
    rationale: ?[]const u8,
    blocking_intent: ?[]const u8,
    measurements: ?Value,
    population: ?Value,
    exceptions: ?Value,
    locations: []const Value,
    excepted_locations: []const Value,
    policy_matches: []const PolicyMatch,
};

const Skipped = struct {
    finding_id: []const u8,
    reason: []const u8,
};

const Worklist = struct {
    tool: ?Value,
    run: ?Value,
    rule_pack: ?Value,
    finding_count: usize,
    candidates: []const Candidate,
    skipped: []const Skipped,
    policy_path: ?[]const u8,
};

// --- CLI ---------------------------------------------------------------------

/// `knap-mcp upgrade-candidates <findings.json|-> [--occurrences <groups.json>]
/// [--policy <knap-policy.json>]`. The worklist JSON is stdout; input and
/// source content are never written.
pub fn cli(ctx: *Ctx, args: [][]const u8) anyerror!u8 {
    var findings_path: ?[]const u8 = null;
    var occurrences_path: ?[]const u8 = null;
    var policy_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (optVal(args, &i, "--occurrences") catch return usage("missing value for --occurrences")) |v| {
            occurrences_path = v;
        } else if (optVal(args, &i, "--policy") catch return usage("missing value for --policy")) |v| {
            policy_path = v;
        } else if (a.len > 1 and a[0] == '-') {
            return usage(try std.fmt.allocPrint(ctx.arena, "unknown option '{s}'", .{a}));
        } else {
            if (findings_path != null) return usage("upgrade-candidates takes exactly one findings artifact");
            findings_path = a;
        }
    }
    const fp = findings_path orelse return usage("upgrade-candidates needs a findings artifact (or -)");

    const findings_bytes = readInput(ctx, fp) catch return fail(ctx);
    var occurrences_bytes: ?[]const u8 = null;
    if (occurrences_path) |op| {
        if (std.mem.eql(u8, op, "-") and std.mem.eql(u8, fp, "-"))
            return usage("findings and --occurrences cannot both read stdin");
        occurrences_bytes = readInput(ctx, op) catch return fail(ctx);
    }

    var pol: policy.Policy = undefined;
    var polp: ?*const policy.Policy = null;
    if (policy_path) |pp| {
        pol = policy.load(ctx, pp) catch return fail(ctx);
        polp = &pol;
    }

    const wl = build(ctx, findings_bytes, occurrences_bytes, polp) catch return fail(ctx);

    var out_buf: [8192]u8 = undefined;
    var out = std.Io.File.stdout().writer(ctx.io, &out_buf);
    writeWorklist(&out.interface, wl) catch return failf(ctx, "cannot write worklist", .{});
    out.interface.writeByte('\n') catch return failf(ctx, "cannot write worklist", .{});
    out.interface.flush() catch return failf(ctx, "cannot write worklist", .{});
    return 0;
}

fn readInput(ctx: *Ctx, path: []const u8) ![]const u8 {
    if (std.mem.eql(u8, path, "-")) {
        var rbuf: [8192]u8 = undefined;
        var r = std.Io.File.stdin().readerStreaming(ctx.io, &rbuf);
        return r.interface.allocRemaining(ctx.arena, .limited(max_artifact_bytes)) catch
            return ctx.fail("cannot read stdin", .{});
    }
    return std.Io.Dir.readFileAlloc(.cwd(), ctx.io, path, ctx.arena, .limited(max_artifact_bytes)) catch
        return ctx.fail("cannot read '{s}'", .{path});
}

fn usage(msg: ?[]const u8) u8 {
    if (msg) |m| std.debug.print("knap-mcp: {s}\n", .{m});
    std.debug.print("usage: knap-mcp upgrade-candidates <findings.json|-> [--occurrences <groups.json>] [--policy <file>]\n", .{});
    return 1;
}

fn fail(ctx: *Ctx) u8 {
    std.debug.print("knap-mcp: {s}\n", .{if (ctx.err_msg.len > 0) ctx.err_msg else "upgrade-candidates failed"});
    return 1;
}

fn failf(ctx: *Ctx, comptime fmt: []const u8, args: anytype) u8 {
    ctx.err_msg = std.fmt.allocPrint(ctx.arena, fmt, args) catch "out of memory";
    return fail(ctx);
}

fn optVal(args: [][]const u8, i: *usize, comptime opt: []const u8) !?[]const u8 {
    const a = args[i.*];
    if (std.mem.eql(u8, a, opt)) {
        i.* += 1;
        if (i.* >= args.len) return error.MissingValue;
        return args[i.*];
    }
    if (std.mem.startsWith(u8, a, opt ++ "=")) return a[opt.len + 1 ..];
    return null;
}

// --- Artifact boundary ---------------------------------------------------------

fn parseJson(ctx: *Ctx, bytes: []const u8, what: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, ctx.arena, bytes, .{}) catch |e|
        ctx.fail("{s}: invalid JSON ({s})", .{ what, @errorName(e) });
}

fn checkHeader(ctx: *Ctx, root: Value, format: []const u8, what: []const u8) !void {
    if (root != .object) return ctx.fail("{s}: top level must be an object", .{what});
    const fid = root.object.get("format_id") orelse return ctx.fail("{s}: missing \"format_id\"", .{what});
    if (fid != .string or !std.mem.eql(u8, fid.string, format))
        return ctx.fail("{s}: unsupported format_id (want '{s}')", .{ what, format });
    const sv = root.object.get("schema_version") orelse return ctx.fail("{s}: missing \"schema_version\"", .{what});
    if (sv != .integer or sv.integer != schema_version)
        return ctx.fail("{s}: unsupported schema_version (want {d})", .{ what, schema_version });
}

fn optStr(v: Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    return switch (v.object.get(key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

fn strictOptStr(ctx: *Ctx, v: Value, key: []const u8, where: []const u8) !?[]const u8 {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    if (x == .null) return null;
    if (x != .string) return ctx.fail("{s}.{s}: expected a string", .{ where, key });
    return x.string;
}

fn strictOptObject(ctx: *Ctx, v: Value, key: []const u8, where: []const u8) !?Value {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    if (x == .null) return null;
    if (x != .object) return ctx.fail("{s}.{s}: expected an object", .{ where, key });
    return x;
}

fn strictOptArray(ctx: *Ctx, v: Value, key: []const u8, where: []const u8) !?[]const Value {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    if (x == .null) return null;
    if (x != .array) return ctx.fail("{s}.{s}: expected an array", .{ where, key });
    return x.array.items;
}

fn strictOptArrayValue(ctx: *Ctx, v: Value, key: []const u8, where: []const u8) !?Value {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    if (x == .null) return null;
    if (x != .array) return ctx.fail("{s}.{s}: expected an array", .{ where, key });
    return x;
}

fn findingId(v: Value) ?[]const u8 {
    return optStr(v, "id");
}

fn ruleView(ctx: *Ctx, f: Value, where: []const u8) !RuleView {
    var out: RuleView = .{};
    const rv = if (f == .object) f.object.get("rule") else null;
    if (rv) |r| {
        switch (r) {
            .string => |s| out.id = s,
            .object => {
                out.id = try strictOptStr(ctx, r, "id", where);
                out.module = try strictOptStr(ctx, r, "module", where);
                out.digest = try strictOptStr(ctx, r, "digest", where);
                out.rationale = try strictOptStr(ctx, r, "rationale", where);
                out.blocking_intent = try strictOptStr(ctx, r, "blocking_intent", where);
            },
            else => return ctx.fail("{s}.rule: expected a string or object", .{where}),
        }
    }
    if (out.id == null) out.id = try strictOptStr(ctx, f, "rule_id", where);
    if (out.module == null) out.module = try strictOptStr(ctx, f, "module", where);
    if (out.digest == null) out.digest = try strictOptStr(ctx, f, "rule_digest", where);
    if (out.blocking_intent == null) out.blocking_intent = try strictOptStr(ctx, f, "blocking_intent", where);
    return out;
}

fn evidenceClass(ctx: *Ctx, f: Value, where: []const u8) !?[]const u8 {
    const ev = if (f == .object) f.object.get("evidence") else null;
    if (ev) |e| {
        switch (e) {
            .string => |s| return s,
            .object => {
                if (try strictOptStr(ctx, e, "class", where)) |c| return c;
                if (try strictOptStr(ctx, e, "kind", where)) |c| return c;
            },
            else => return ctx.fail("{s}.evidence: expected a string or object", .{where}),
        }
    }
    return strictOptStr(ctx, f, "evidence_class", where);
}

fn parseOccurrenceGroups(ctx: *Ctx, bytes: []const u8) ![]OccurrenceGroup {
    const root = try parseJson(ctx, bytes, "occurrence groups");
    try checkHeader(ctx, root, occurrences_format, "occurrence groups");
    const groups_v = root.object.get("groups") orelse
        return ctx.fail("occurrence groups: missing \"groups\"", .{});
    if (groups_v != .array) return ctx.fail("occurrence groups: \"groups\" must be an array", .{});
    var out: std.ArrayList(OccurrenceGroup) = .empty;
    for (groups_v.array.items, 0..) |g, i| {
        const where = try std.fmt.allocPrint(ctx.arena, "occurrence groups.groups[{d}]", .{i});
        if (g != .object) return ctx.fail("{s}: expected an object", .{where});
        const id = (try strictOptStr(ctx, g, "finding_id", where)) orelse
            (try strictOptStr(ctx, g, "finding", where)) orelse
            return ctx.fail("{s}: missing \"finding_id\"", .{where});
        if (id.len == 0) return ctx.fail("{s}.finding_id: empty", .{where});
        const occs = (try strictOptArray(ctx, g, "occurrences", where)) orelse
            return ctx.fail("{s}: missing \"occurrences\"", .{where});
        const pop = try strictOptObject(ctx, g, "population", where);
        try out.append(ctx.arena, .{ .finding_id = id, .occurrences = occs, .population = pop });
    }
    return out.items;
}

// --- Mapping -------------------------------------------------------------------

pub fn build(ctx: *Ctx, findings_bytes: []const u8, occurrences_bytes: ?[]const u8, pol: ?*const policy.Policy) !Worklist {
    const root = try parseJson(ctx, findings_bytes, "findings artifact");
    try checkHeader(ctx, root, findings_format, "findings artifact");
    const fv = root.object.get("findings") orelse
        return ctx.fail("findings artifact: missing \"findings\"", .{});
    if (fv != .array) return ctx.fail("findings artifact: \"findings\" must be an array", .{});
    if (fv.array.items.len > max_findings)
        return ctx.fail("findings artifact: too many findings ({d}; limit {d})", .{ fv.array.items.len, max_findings });

    var groups: []OccurrenceGroup = &.{};
    if (occurrences_bytes) |bytes| groups = try parseOccurrenceGroups(ctx, bytes);

    var items: std.ArrayList(Value) = .empty;
    var seen: std.StringHashMap(void) = .init(ctx.arena);
    for (fv.array.items, 0..) |f, i| {
        const where = try std.fmt.allocPrint(ctx.arena, "findings[{d}]", .{i});
        if (f != .object) return ctx.fail("{s}: expected an object", .{where});
        const id = findingId(f) orelse return ctx.fail("{s}: missing string \"id\"", .{where});
        if (id.len == 0) return ctx.fail("{s}.id: empty", .{where});
        const dup = try seen.getOrPut(id);
        if (dup.found_existing) return ctx.fail("{s}: duplicate finding id '{s}'", .{ where, id });
        try items.append(ctx.arena, f);
    }
    std.mem.sort(Value, items.items, {}, struct {
        fn less(_: void, a: Value, b: Value) bool {
            return std.mem.lessThan(u8, findingId(a).?, findingId(b).?);
        }
    }.less);

    var candidates: std.ArrayList(Candidate) = .empty;
    var skipped: std.ArrayList(Skipped) = .empty;
    const content_root = contentRoot(root);
    for (items.items) |f| {
        try mapFinding(ctx, root, f, groups, pol, content_root, &candidates, &skipped);
    }
    for (groups) |g| {
        if (!g.matched) try skipped.append(ctx.arena, .{
            .finding_id = g.finding_id,
            .reason = "occurrence group has no matching finding",
        });
    }
    std.mem.sort(Skipped, skipped.items, {}, struct {
        fn less(_: void, a: Skipped, b: Skipped) bool {
            return std.mem.lessThan(u8, a.finding_id, b.finding_id);
        }
    }.less);

    return .{
        .tool = root.object.get("tool"),
        .run = root.object.get("run"),
        .rule_pack = root.object.get("rule_pack"),
        .finding_count = items.items.len,
        .candidates = candidates.items,
        .skipped = skipped.items,
        .policy_path = if (pol) |p| p.path else null,
    };
}

fn contentRoot(root: Value) []const u8 {
    const run = root.object.get("run") orelse return "content";
    if (run != .object) return "content";
    const raw = switch (run.object.get("content_root") orelse run.object.get("contentRoot") orelse return "content") {
        .string => |s| s,
        else => return "content",
    };
    var clean = std.mem.trim(u8, raw, "/");
    if (std.mem.startsWith(u8, clean, "./")) clean = clean[2..];
    return clean;
}

fn mapFinding(
    ctx: *Ctx,
    root: Value,
    f: Value,
    groups: []OccurrenceGroup,
    pol: ?*const policy.Policy,
    content_root: []const u8,
    candidates: *std.ArrayList(Candidate),
    skipped: *std.ArrayList(Skipped),
) !void {
    const id = findingId(f).?;
    const where = try std.fmt.allocPrint(ctx.arena, "finding '{s}'", .{id});
    const rv = try ruleView(ctx, f, where);
    const ev_class = try evidenceClass(ctx, f, where);

    var occs: std.ArrayList(Value) = .empty;
    var pop = try strictOptObject(ctx, f, "population", where);
    if (try strictOptArray(ctx, f, "occurrences", where)) |inline_occs| {
        for (inline_occs) |o| try occs.append(ctx.arena, o);
    }
    for (groups) |*g| {
        if (!std.mem.eql(u8, g.finding_id, id)) continue;
        g.matched = true;
        for (g.occurrences) |o| try occs.append(ctx.arena, o);
        if (pop == null) pop = g.population;
    }

    const kind = try classify(ctx, rv, ev_class, hasLogicalPopulation(pop)) orelse {
        try skipped.append(ctx.arena, .{ .finding_id = id, .reason = "no transformation mapping for this rule and evidence class" });
        return;
    };
    if (occs.items.len == 0) {
        try skipped.append(ctx.arena, .{ .finding_id = id, .reason = "no physical occurrences supplied" });
        return;
    }
    if (occs.items.len > max_occurrences_per_finding) {
        try skipped.append(ctx.arena, .{ .finding_id = id, .reason = "too many physical occurrences for a review candidate" });
        return;
    }

    var actionable: std.ArrayList(Value) = .empty;
    var excepted: std.ArrayList(Value) = .empty;
    var imprecise = false;
    for (occs.items) |o| {
        if (!preciseOccurrence(o)) {
            imprecise = true;
            continue;
        }
        if (isExcepted(o)) {
            try excepted.append(ctx.arena, o);
        } else {
            try actionable.append(ctx.arena, o);
        }
    }
    if (imprecise) {
        try skipped.append(ctx.arena, .{ .finding_id = id, .reason = "an occurrence lacks a repository-relative path or precise byte/line span" });
        return;
    }
    if (actionable.items.len == 0) {
        try skipped.append(ctx.arena, .{ .finding_id = id, .reason = "every precise occurrence is explicitly excepted" });
        return;
    }

    const rationale = rv.rationale orelse packRationale(root, rv.id);
    var matches: std.ArrayList(PolicyMatch) = .empty;
    if (pol) |p| {
        for (actionable.items) |o| {
            const path = optStr(o, "path").?;
            const rel = contentRelative(path, content_root);
            if (p.match(rel)) |c| try matches.append(ctx.arena, .{ .path = path, .content_path = rel, .collection = c });
        }
    }

    const cand_id = try candidateId(ctx, id);
    const n = actionable.items.len;
    const title = switch (kind) {
        .review_repeated_boilerplate => try std.fmt.allocPrint(ctx.arena, "Review repeated boilerplate in {d} actionable occurrence{s}", .{ n, if (n == 1) "" else "s" }),
        .reconcile_companion_divergence => try std.fmt.allocPrint(ctx.arena, "Reconcile companion divergence in {d} actionable occurrence{s}", .{ n, if (n == 1) "" else "s" }),
    };
    try candidates.append(ctx.arena, .{
        .id = cand_id,
        .kind = kind,
        .title = title,
        .finding_id = id,
        .rule_id = rv.id,
        .rule_digest = rv.digest,
        .module = rv.module,
        .evidence_class = ev_class,
        .rationale = rationale,
        .blocking_intent = rv.blocking_intent,
        .measurements = try strictOptObject(ctx, f, "measurements", where),
        .population = pop,
        .exceptions = try strictOptArrayValue(ctx, f, "exceptions", where),
        .locations = actionable.items,
        .excepted_locations = excepted.items,
        .policy_matches = matches.items,
    });
}

fn classify(ctx: *Ctx, rv: RuleView, ev_class: ?[]const u8, logical_population: bool) !?Kind {
    const rule = try normTag(ctx, rv.id orelse "");
    const module = try normTag(ctx, rv.module orelse "");
    const evidence = try normTag(ctx, ev_class orelse "");
    const joined = try std.fmt.allocPrint(ctx.arena, "{s} {s} {s}", .{ rule, module, evidence });
    const companion = std.mem.indexOf(u8, joined, "companion") != null;
    const divergence = std.mem.indexOf(u8, joined, "diverg") != null or
        std.mem.indexOf(u8, joined, "mismatch") != null or
        std.mem.indexOf(u8, joined, "drift") != null;
    if (companion and divergence) return .reconcile_companion_divergence;

    const boilerplate = std.mem.indexOf(u8, joined, "boilerplate") != null or
        std.mem.indexOf(u8, joined, "exact_duplicate") != null or
        std.mem.indexOf(u8, joined, "repeated_passage") != null or
        std.mem.indexOf(u8, joined, "repeated_sentence") != null or
        std.mem.indexOf(u8, module, "text_exact_duplicate_passages") != null or
        std.mem.indexOf(u8, module, "text_repeated_sentences") != null;
    if (boilerplate and !companion and !logical_population) return .review_repeated_boilerplate;
    return null;
}

fn normTag(ctx: *Ctx, s: []const u8) ![]const u8 {
    const out = try ctx.arena.alloc(u8, s.len);
    for (s, out) |c, *d| {
        d.* = if (std.ascii.isAlphanumeric(c)) std.ascii.toLower(c) else '_';
    }
    return out;
}

fn packRationale(root: Value, rule_id: ?[]const u8) ?[]const u8 {
    const id = rule_id orelse return null;
    const rp = root.object.get("rule_pack") orelse return null;
    if (rp != .object) return null;
    const rules = rp.object.get("rules") orelse return null;
    switch (rules) {
        .object => |obj| {
            const r = obj.get(id) orelse return null;
            return optStr(r, "rationale");
        },
        .array => |arr| {
            for (arr.items) |r| {
                if (optStr(r, "id")) |rid| if (std.mem.eql(u8, rid, id)) return optStr(r, "rationale");
            }
        },
        else => {},
    }
    return null;
}

fn candidateId(ctx: *Ctx, finding_id: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(finding_id, &digest, .{});
    const short = std.fmt.bytesToHex(digest[0..8].*, .lower);
    return std.fmt.allocPrint(ctx.arena, "uc-{s}", .{short});
}

fn preciseOccurrence(v: Value) bool {
    if (v != .object) return false;
    const path = optStr(v, "path") orelse return false;
    if (!relativePathOk(path)) return false;
    const span = v.object.get("span") orelse return false;
    if (span != .object) return false;
    const start = span.object.get("start") orelse return false;
    const end = span.object.get("end") orelse return false;
    return endpointOk(start) and endpointOk(end);
}

fn endpointOk(v: Value) bool {
    if (v != .object) return false;
    const byte = v.object.get("byte") orelse return false;
    const line = v.object.get("line") orelse return false;
    const column = v.object.get("column") orelse return false;
    if (byte != .integer or byte.integer < 0) return false;
    if (line != .integer or line.integer < 1) return false;
    if (column != .integer or column.integer < 1) return false;
    return true;
}

fn relativePathOk(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or path[0] == '\\') return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
        if (std.mem.indexOfScalar(u8, seg, '\\') != null) return false;
    }
    return true;
}

fn isExcepted(v: Value) bool {
    if (v != .object) return false;
    return switch (v.object.get("excepted") orelse return false) {
        .bool => |b| b,
        else => false,
    };
}

fn contentRelative(path: []const u8, content_root: []const u8) []const u8 {
    var p = path;
    if (std.mem.startsWith(u8, p, "./")) p = p[2..];
    if (content_root.len > 0 and std.mem.startsWith(u8, p, content_root) and p.len > content_root.len and p[content_root.len] == '/')
        return p[content_root.len + 1 ..];
    return p;
}

// --- Output --------------------------------------------------------------------

fn writeWorklist(w: *std.Io.Writer, wl: Worklist) !void {
    try w.writeAll("{\"schema\":");
    try S.value(output_schema, .{}, w);
    try w.writeAll(",\"read_only\":true,\"source\":{\"format_id\":");
    try S.value(findings_format, .{}, w);
    try w.print(",\"schema_version\":{d}", .{schema_version});
    if (wl.tool) |v| {
        try w.writeAll(",\"tool\":");
        try S.value(v, .{}, w);
    }
    if (wl.run) |v| {
        try w.writeAll(",\"run\":");
        try S.value(v, .{}, w);
    }
    if (wl.rule_pack) |v| {
        try w.writeAll(",\"rule_pack\":");
        try S.value(v, .{}, w);
    }
    try w.writeAll("},\"summary\":");
    try w.print("{{\"findings\":{d},\"candidates\":{d},\"skipped\":{d}}}", .{ wl.finding_count, wl.candidates.len, wl.skipped.len });
    try w.writeAll(",\"candidates\":[");
    for (wl.candidates, 0..) |c, i| {
        if (i > 0) try w.writeAll(",");
        try writeCandidate(w, c, wl.policy_path);
    }
    try w.writeAll("],\"skipped\":[");
    for (wl.skipped, 0..) |s, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"finding_id\":");
        try S.value(s.finding_id, .{}, w);
        try w.writeAll(",\"reason\":");
        try S.value(s.reason, .{}, w);
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

fn writeCandidate(w: *std.Io.Writer, c: Candidate, policy_path: ?[]const u8) !void {
    try w.writeAll("{\"id\":");
    try S.value(c.id, .{}, w);
    try w.writeAll(",\"kind\":");
    try S.value(@tagName(c.kind), .{}, w);
    try w.writeAll(",\"status\":\"human_review\",\"title\":");
    try S.value(c.title, .{}, w);
    try w.writeAll(",\"trace\":{\"finding_id\":");
    try S.value(c.finding_id, .{}, w);
    try w.writeAll(",\"rule_id\":");
    try writeOptStr(w, c.rule_id);
    try w.writeAll(",\"rule_digest\":");
    try writeOptStr(w, c.rule_digest);
    try w.writeAll(",\"module\":");
    try writeOptStr(w, c.module);
    try w.writeAll(",\"evidence_class\":");
    try writeOptStr(w, c.evidence_class);
    try w.writeAll("},\"rationale\":");
    try writeOptStr(w, c.rationale);
    try w.writeAll(",\"measurements\":");
    try writeOptValue(w, c.measurements);
    try w.writeAll(",\"population\":");
    try writeOptValue(w, c.population);
    try w.writeAll(",\"locations\":");
    try writeValueArray(w, c.locations);
    try w.writeAll(",\"constraints\":{\"read_only\":true,\"source_mutation\":\"none\",\"human_review_required\":true,\"enforcement\":\"consumer_owned\",\"blocking_intent\":");
    try writeOptStr(w, c.blocking_intent);
    try w.writeAll(",\"population_scope\":");
    try S.value(if (hasLogicalPopulation(c.population)) "logical_population" else "physical_occurrences", .{}, w);
    try w.writeAll(",\"frozen_bytes\":[\"frontmatter\",\"canonical ids\",\"wiki-link targets\",\"Boris components\"],\"exceptions\":");
    if (c.exceptions) |x| try S.value(x, .{}, w) else try w.writeAll("[]");
    try w.writeAll(",\"excepted_occurrences\":");
    try writeValueArray(w, c.excepted_locations);
    try w.writeAll("},\"transformation_hooks\":[");
    try writeHook(w, "knap_extract", "lift a human-selected section or companion into template data");
    try w.writeAll(",");
    try writeHook(w, "knap_doc_voice", "rewrite prose only after human approval and only inside policy-granted regions");
    try w.writeAll(",");
    try writeHook(w, "knap_publish_check", "validate a human-approved patched record before publication");
    try w.writeAll("],\"policy\":");
    if (policy_path) |pp| {
        try w.writeAll("{\"path\":");
        try S.value(pp, .{}, w);
        try w.writeAll(",\"matches\":[");
        for (c.policy_matches, 0..) |m, i| {
            if (i > 0) try w.writeAll(",");
            try writePolicyMatch(w, m);
        }
        try w.writeAll("]}");
    } else {
        try w.writeAll("null");
    }
    try w.writeAll("}");
}

fn writeHook(w: *std.Io.Writer, tool: []const u8, use: []const u8) !void {
    try w.writeAll("{\"tool\":");
    try S.value(tool, .{}, w);
    try w.writeAll(",\"use\":");
    try S.value(use, .{}, w);
    try w.writeAll("}");
}

fn writePolicyMatch(w: *std.Io.Writer, m: PolicyMatch) !void {
    const c = m.collection;
    try w.writeAll("{\"path\":");
    try S.value(m.path, .{}, w);
    try w.writeAll(",\"content_path\":");
    try S.value(m.content_path, .{}, w);
    try w.writeAll(",\"collection\":");
    try S.value(c.name, .{}, w);
    try w.writeAll(",\"score\":{\"min\":");
    try writeOptFloat(w, c.score.min);
    try w.writeAll(",\"max\":");
    try writeOptFloat(w, c.score.max);
    try w.writeAll(",\"mean_min\":");
    try writeOptFloat(w, c.score.mean_min);
    try w.writeAll("},\"signal_rules\":[");
    var n: usize = 0;
    for (density.specs) |sp| {
        if (sp.id == .overload) continue;
        const r = c.signals.get(sp.id);
        if (r.mode == .score and r.cap == null) continue;
        if (n > 0) try w.writeAll(",");
        n += 1;
        try w.writeAll("{\"signal\":");
        try S.value(@tagName(sp.id), .{}, w);
        try w.writeAll(",\"mode\":");
        try S.value(@tagName(r.mode), .{}, w);
        try w.writeAll(",\"cap\":");
        if (r.cap) |cap| try w.print("{d}", .{cap}) else try w.writeAll("null");
        try w.writeAll("}");
    }
    try w.writeAll("],\"voice\":");
    if (c.voice) |v| {
        try w.writeAll("{\"tones\":[");
        for (v.tones, 0..) |tone, i| {
            if (i > 0) try w.writeAll(",");
            try S.value(@tagName(tone), .{}, w);
        }
        try w.writeAll("],\"regions\":[");
        for (v.regions, 0..) |region, i| {
            if (i > 0) try w.writeAll(",");
            try S.value(@tagName(region), .{}, w);
        }
        try w.writeAll("]}");
    } else {
        try w.writeAll("null");
    }
    try w.writeAll("}");
}

fn hasLogicalPopulation(pop: ?Value) bool {
    const p = pop orelse return false;
    if (p != .object) return false;
    const logical = p.object.get("logical") orelse return false;
    return logical != .null;
}

fn writeValueArray(w: *std.Io.Writer, items: []const Value) !void {
    try w.writeAll("[");
    for (items, 0..) |v, i| {
        if (i > 0) try w.writeAll(",");
        try S.value(v, .{}, w);
    }
    try w.writeAll("]");
}

fn writeOptValue(w: *std.Io.Writer, v: ?Value) !void {
    if (v) |x| try S.value(x, .{}, w) else try w.writeAll("null");
}

fn writeOptStr(w: *std.Io.Writer, s: ?[]const u8) !void {
    if (s) |x| try S.value(x, .{}, w) else try w.writeAll("null");
}

fn writeOptFloat(w: *std.Io.Writer, x: ?f64) !void {
    if (x) |n| try w.print("{d}", .{n}) else try w.writeAll("null");
}

// --- Tests ---------------------------------------------------------------------

const testing = std.testing;

fn testCtx(a: std.mem.Allocator, env: *std.process.Environ.Map) Ctx {
    return .{
        .arena = a,
        .gpa = a,
        .io = testing.io,
        .environ = env,
        .engines = .{ .k4o = "k4o", .dogbed = "dogbed" },
        .backend_kind = .mock,
        .templates_dir = "templates",
        .store_dir = "unused",
        .project_root = ".",
    };
}

const sample_findings =
    \\{"format_id":"boris-content-audit-findings","schema_version":1,
    \\"tool":{"name":"boris-content-audit","version":"test"},
    \\"run":{"id":"run-1","content_root":"content","revision":"ce44821f"},
    \\"rule_pack":{"id":"filed","version":"1","digest":"sha256:pack","rules":[
    \\{"id":"filed.repeated-aphorism-ending","rationale":"A repeated generic closer makes distinct aphorisms read as boilerplate."},
    \\{"id":"filed.companion-divergence","rationale":"Embedded and standalone companion copies should be reconciled deliberately."}
    \\]},
    \\"findings":[
    \\{"id":"z/unknown","rule":{"id":"unknown.rule","module":"text.literal-inventory"},"evidence":{"class":"literal_inventory"},"occurrences":[]},
    \\{"id":"a/repeated","rule":{"id":"filed.repeated-aphorism-ending","module":"text.repeated-sentences","digest":"sha256:rule-a","blocking_intent":"advisory"},"evidence":{"class":"repeated_boilerplate"},
    \\"measurements":{"occurrence_count":3,"distinct_record_count":3},
    \\"exceptions":[{"id":"ex-1","reason":"reviewed refrain"}],
    \\"occurrences":[
    \\{"path":"content/aphorisms/APH-0007.md","record_id":"APH-0007","span":{"start":{"byte":10,"line":3,"column":1},"end":{"byte":42,"line":3,"column":33}}},
    \\{"path":"content/aphorisms/APH-0008.md","record_id":"APH-0008","excepted":true,"exception":"ex-1","span":{"start":{"byte":11,"line":4,"column":1},"end":{"byte":43,"line":4,"column":33}}},
    \\{"path":"content/aphorisms/APH-0009.md","record_id":"APH-0009","span":{"start":{"byte":12,"line":5,"column":1},"end":{"byte":44,"line":5,"column":33}}}
    \\]},
    \\{"id":"b/companion","rule":{"id":"filed.companion-divergence","module":"text.exact-duplicate-passages","digest":"sha256:rule-b","blocking_intent":"advisory"},"evidence":{"class":"companion_divergence"},
    \\"measurements":{"divergent_bytes":17},
    \\"population":{"physical":{"occurrences":2,"records":2},"logical":{"id":"LL-0042/companion","kind":"embedded_companion","evidence":["relation:companion"],"members":["lorelog/LL-0042","haikus/HAI-0042"]}},
    \\"occurrences":[
    \\{"path":"content/lorelog/LL-0042.md","record_id":"LL-0042","role":"embedded","span":{"start":{"byte":100,"line":9,"column":1},"end":{"byte":160,"line":11,"column":20}}},
    \\{"path":"content/haikus/HAI-0042.md","record_id":"HAI-0042","role":"standalone","span":{"start":{"byte":70,"line":6,"column":1},"end":{"byte":130,"line":8,"column":20}}}
    \\]}
    \\]}
;

fn buildSample(a: std.mem.Allocator) !struct { ctx: Ctx, wl: Worklist } {
    var env: std.process.Environ.Map = .init(a);
    var ctx = testCtx(a, &env);
    const wl = try build(&ctx, sample_findings, null, null);
    return .{ .ctx = ctx, .wl = wl };
}

test "findings map to review candidates with evidence, rationale and exact locations" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try buildSample(arena.allocator());
    try testing.expectEqual(@as(usize, 3), r.wl.finding_count);
    try testing.expectEqual(@as(usize, 2), r.wl.candidates.len);
    try testing.expectEqual(@as(usize, 0), r.ctx.calls);
    try testing.expectEqual(@as(usize, 1), r.wl.skipped.len);

    const first = r.wl.candidates[0];
    try testing.expectEqualStrings("a/repeated", first.finding_id);
    try testing.expectEqual(Kind.review_repeated_boilerplate, first.kind);
    try testing.expectEqualStrings("A repeated generic closer makes distinct aphorisms read as boilerplate.", first.rationale.?);
    try testing.expectEqual(@as(usize, 2), first.locations.len);
    try testing.expectEqual(@as(usize, 1), first.excepted_locations.len);
    try testing.expectEqualStrings("content/aphorisms/APH-0007.md", optStr(first.locations[0], "path").?);

    const second = r.wl.candidates[1];
    try testing.expectEqual(Kind.reconcile_companion_divergence, second.kind);
    try testing.expect(hasLogicalPopulation(second.population));
    try testing.expectEqual(@as(usize, 2), second.locations.len);
    try testing.expectEqualStrings("z/unknown", r.wl.skipped[0].finding_id);
}

test "imprecise occurrences are skipped rather than approximated" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    var ctx = testCtx(a, &env);
    const bad =
        \\{"format_id":"boris-content-audit-findings","schema_version":1,"findings":[
        \\{"id":"x","rule":{"id":"repeated-boilerplate"},"evidence":{"class":"repeated_boilerplate"},"occurrences":[{"path":"../x.md","span":{"start":{"byte":0,"line":1,"column":1},"end":{"byte":1,"line":1,"column":2}}}]}
        \\]}
    ;
    const wl = try build(&ctx, bad, null, null);
    try testing.expectEqual(@as(usize, 0), wl.candidates.len);
    try testing.expectEqual(@as(usize, 1), wl.skipped.len);
}

test "occurrence sidecar groups merge and unmatched groups are reported" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    var ctx = testCtx(a, &env);
    const findings =
        \\{"format_id":"boris-content-audit-findings","schema_version":1,"findings":[
        \\{"id":"r","rule":{"id":"repeated-boilerplate"},"evidence":{"class":"repeated_boilerplate"}}
        \\]}
    ;
    const groups =
        \\{"format_id":"boris-content-audit-occurrence-groups","schema_version":1,"groups":[
        \\{"finding_id":"r","occurrences":[{"path":"content/x.md","span":{"start":{"byte":0,"line":1,"column":1},"end":{"byte":1,"line":1,"column":2}}}]},
        \\{"finding_id":"missing","occurrences":[]}
        \\]}
    ;
    const wl = try build(&ctx, findings, groups, null);
    try testing.expectEqual(@as(usize, 1), wl.candidates.len);
    try testing.expectEqual(@as(usize, 1), wl.candidates[0].locations.len);
    try testing.expectEqual(@as(usize, 1), wl.skipped.len);
    try testing.expectEqualStrings("missing", wl.skipped[0].finding_id);
}

test "policy facts annotate candidates without changing the mapping" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    var ctx = testCtx(a, &env);
    const p = try policy.parse(&ctx, "test-policy.json",
        \\{"schema":"knap-policy/1","collections":[{"name":"aphorisms","glob":"aphorisms/**","signals":{"tables":"forbid"},"score":{"min":20,"max":80,"mean_min":30},"voice":{"tones":["mild"],"regions":["paragraphs"]}}]}
    );
    const wl = try build(&ctx, sample_findings, null, &p);
    try testing.expectEqual(@as(usize, 2), wl.candidates.len);
    const repeated = wl.candidates[0];
    try testing.expectEqual(@as(usize, 2), repeated.policy_matches.len);
    try testing.expectEqualStrings("aphorisms", repeated.policy_matches[0].collection.name);
    try testing.expectEqualStrings("aphorisms/APH-0007.md", repeated.policy_matches[0].content_path);
}

test "exact duplication inside a logical population stays audit evidence" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    var ctx = testCtx(a, &env);
    const json =
        \\{"format_id":"boris-content-audit-findings","schema_version":1,"findings":[
        \\{"id":"copy","rule":{"id":"exact-duplicates","module":"text.exact-duplicate-passages"},"evidence":{"class":"exact_duplicate_passage"},"population":{"logical":{"id":"refrain","kind":"refrain","members":["a","b"]}},"occurrences":[{"path":"content/a.md","span":{"start":{"byte":0,"line":1,"column":1},"end":{"byte":1,"line":1,"column":2}}}]}
        \\]}
    ;
    const wl = try build(&ctx, json, null, null);
    try testing.expectEqual(@as(usize, 0), wl.candidates.len);
    try testing.expectEqual(@as(usize, 1), wl.skipped.len);
}

test "output is deterministic and carries traceable spans" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try buildSample(arena.allocator());
    var out1: std.Io.Writer.Allocating = .init(arena.allocator());
    var out2: std.Io.Writer.Allocating = .init(arena.allocator());
    try writeWorklist(&out1.writer, r.wl);
    try writeWorklist(&out2.writer, r.wl);
    try testing.expectEqualStrings(out1.written(), out2.written());
    const v = try std.json.parseFromSliceLeaky(Value, arena.allocator(), out1.written(), .{});
    try testing.expectEqualStrings(output_schema, v.object.get("schema").?.string);
    const candidates = v.object.get("candidates").?.array.items;
    try testing.expectEqual(@as(usize, 2), candidates.len);
    const locations = candidates[0].object.get("locations").?.array.items;
    const span_v = locations[0].object.get("span").?;
    try testing.expect(span_v.object.get("start").?.object.get("line").?.integer == 3);
}
