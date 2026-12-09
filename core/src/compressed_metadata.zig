const std = @import("std");
const Reader = @import("audio_file.zig").Reader;
const wav = @import("wav_metadata.zig");
const query = @import("query.zig");
const ucs = @import("ucs.zig");

const MAX_FIELDS = 4096;
const MAX_FIELD = 64 * 1024;
pub const Format = enum { sniff, mp3 };

pub const HeaderInfo = struct {
    duration_ms: i32 = 0,
    channels: ?u32 = null,
    sample_rate: ?u32 = null,
    bit_depth: ?u32 = null,
    encoding: ?u32 = null,
};

/// Reads FLAC STREAMINFO header (42 bytes at offset 0) without decoding audio.
pub fn headerInfo(reader: Reader) !?HeaderInfo {
    if (reader.size < 42) return null;
    var buf: [42]u8 = undefined;
    if (try reader.readAll(&buf, 0) != buf.len) return null;
    if (!std.mem.eql(u8, buf[0..4], "fLaC")) return null;
    if ((buf[4] & 0x7f) != 0) return null;
    const block_size = std.mem.readInt(u24, buf[5..8], .big);
    if (block_size < 34) return null;
    const packed_info = std.mem.readInt(u64, buf[18..26], .big);
    const sample_rate: u32 = @intCast((packed_info >> 44) & 0xfffff);
    const channels: u32 = @intCast(((packed_info >> 41) & 0x7) + 1);
    const bit_depth: u32 = @intCast(((packed_info >> 36) & 0x1f) + 1);
    const total_samples: u64 = packed_info & 0x0f_ffff_ffff;
    if (sample_rate == 0) return null;
    const duration_ms: i32 = if (total_samples > 0)
        @intCast(@min((@as(u128, total_samples) * 1000) / sample_rate, std.math.maxInt(i32)))
    else
        0;
    return .{
        .duration_ms = duration_ms,
        .channels = if (channels > 0 and channels <= 256) channels else null,
        .sample_rate = if (sample_rate <= 384_000) sample_rate else null,
        .bit_depth = if (bit_depth > 0 and bit_depth <= 64) bit_depth else null,
        .encoding = 1,
    };
}

/// Metadata only: no decoder, artwork, source writes or unbounded tag allocation.
pub fn read(allocator: std.mem.Allocator, all: *std.ArrayList(u8), description: *std.ArrayList(u8), reader: Reader, format: Format, budget: usize) !bool {
    return readWithCategory(allocator, all, description, null, reader, format, budget);
}

pub fn readWithCategory(allocator: std.mem.Allocator, all: *std.ArrayList(u8), description: *std.ArrayList(u8), ucs_id: ?*?u32, reader: Reader, format: Format, budget: usize) !bool {
    var state = State{ .allocator = allocator, .all = all, .description = description, .ucs_id = ucs_id, .reader = reader, .remaining = budget };
    var header: [10]u8 = @splat(0);
    const n = try reader.readAll(&header, 0);
    if (n >= 10 and std.mem.eql(u8, header[0..3], "ID3")) {
        try state.id3(header);
    } else if (n >= 4 and std.mem.eql(u8, header[0..4], "fLaC")) {
        try state.flac();
    } else if (n >= 4 and std.mem.eql(u8, header[0..4], "OggS")) {
        try state.ogg();
    } else if (n >= 8 and std.mem.eql(u8, header[4..8], "ftyp")) {
        try state.mp4();
    } else if (n >= 10 and std.mem.eql(u8, header[0..4], "FORM")) {
        var tail: [2]u8 = undefined;
        if (try reader.readAll(&tail, 10) == 2) {
            var form_header: [12]u8 = undefined;
            @memcpy(form_header[0..10], &header);
            @memcpy(form_header[10..12], &tail);
            if (std.mem.eql(u8, form_header[8..12], "AIFF") or std.mem.eql(u8, form_header[8..12], "AIFC")) {
                try state.aiff(form_header);
            }
        }
    } else if (format == .mp3) {
        try state.id3v1();
    }
    return state.limited;
}

/// Parses an already-buffered ID3v2 tag (e.g. embedded in a WAV `id3 ` chunk).
pub fn readId3Bytes(allocator: std.mem.Allocator, all: *std.ArrayList(u8), description: *std.ArrayList(u8), data: []const u8, budget: usize) !bool {
    return readId3BytesWithCategory(allocator, all, description, null, data, budget);
}

pub fn readId3BytesWithCategory(allocator: std.mem.Allocator, all: *std.ArrayList(u8), description: *std.ArrayList(u8), ucs_id: ?*?u32, data: []const u8, budget: usize) !bool {
    if (data.len < 10 or !std.mem.eql(u8, data[0..3], "ID3")) return false;
    var state = State{
        .allocator = allocator,
        .all = all,
        .description = description,
        .ucs_id = ucs_id,
        .reader = .{ .handle = undefined, .io = undefined, .size = data.len, .prefix = data },
        .remaining = @min(budget, data.len),
    };
    try state.id3(data[0..10].*);
    return state.limited;
}

const State = struct {
    allocator: std.mem.Allocator,
    all: *std.ArrayList(u8),
    description: *std.ArrayList(u8),
    ucs_id: ?*?u32 = null,
    reader: Reader,
    remaining: usize,
    limited: bool = false,

    fn bytes(self: *State, offset: u64, size: usize, maximum: usize) !?[]u8 {
        if (size > self.remaining or size > maximum) {
            self.limited = true;
            return null;
        }
        const out = try self.allocator.alloc(u8, size);
        errdefer self.allocator.free(out);
        if (try self.reader.readAll(out, offset) != size) return error.TruncatedMetadata;
        self.remaining -= size;
        return out;
    }

    fn value(self: *State, key: []const u8, value_: []const u8) !void {
        if (!textField(key)) return;
        if (self.ucs_id) |target| if (target.* == null and keyEquals(key, "CATID")) {
            const trimmed = std.mem.trim(u8, value_, " \t\r\n");
            if (trimmed.len > 0) target.* = ucs.lookupIgnoreCase(trimmed);
        };
        try wav.clean(self.allocator, self.all, value_);
        if (descriptive(key)) try wav.clean(self.allocator, self.description, value_);
    }

    // ID3v2 is authoritative when present. Only MP3 callers may interpret a
    // trailing TAG block; arbitrary container payloads can contain those bytes.
    fn id3v1(self: *State) !void {
        if (self.reader.size < 128) return;
        const raw = (try self.bytes(self.reader.size - 128, 128, MAX_FIELD)) orelse return;
        defer self.allocator.free(raw);
        if (!std.mem.eql(u8, raw[0..3], "TAG")) return;
        const comment_end: usize = if (raw[125] == 0 and raw[126] != 0) 125 else 127;
        const fields = [_]struct { key: []const u8, start: usize, end: usize }{
            .{ .key = "TITLE", .start = 3, .end = 33 },
            .{ .key = "ARTIST", .start = 33, .end = 63 },
            .{ .key = "ALBUM", .start = 63, .end = 93 },
            .{ .key = "COMMENT", .start = 97, .end = comment_end },
        };
        for (fields) |field| {
            const padded = raw[field.start..field.end];
            const end = std.mem.indexOfScalar(u8, padded, 0) orelse padded.len;
            const decoded = try decode(self.allocator, 0, std.mem.trim(u8, padded[0..end], " "));
            defer self.allocator.free(decoded);
            try self.value(field.key, decoded);
        }
    }

    fn id3(self: *State, header: [10]u8) !void {
        const version = header[3];
        const tag_flags = header[5];
        if (version < 2 or version > 4 or header[4] == 255) return error.MalformedMetadata;
        const size = try synchsafe(header[6..10]);
        const end: u64 = @as(u64, size) + 10;
        if (end > self.reader.size) return error.TruncatedMetadata;
        if (version == 2 and tag_flags & 0x40 != 0) {
            self.limited = true;
            return;
        }
        if (version < 4 and tag_flags & 0x80 != 0) {
            // The tag header stores the physical size, but v2.2/v2.3 frame
            // and extended-header sizes describe bytes before unsynchronisation.
            const raw = (try self.bytes(10, size, self.remaining)) orelse return;
            defer self.allocator.free(raw);
            const used = deunsync(raw);
            var nested = self.*;
            nested.reader.size = used;
            nested.reader.prefix = raw[0..used];
            nested.remaining = used;
            try nested.id3Frames(version, tag_flags, 0, used);
            self.limited = nested.limited;
            return;
        }
        try self.id3Frames(version, tag_flags, 10, end);
    }

    fn id3Frames(self: *State, version: u8, tag_flags: u8, start: u64, end: u64) !void {
        var pos = start;
        if (version >= 3 and tag_flags & 0x40 != 0) {
            var ext: [4]u8 = undefined;
            if (end - pos < 4 or try self.reader.readAll(&ext, pos) != 4) return error.TruncatedMetadata;
            const len: u64 = if (version == 4) try synchsafe(&ext) else @as(u64, std.mem.readInt(u32, &ext, .big)) + 4;
            if (len < (if (version == 4) @as(u64, 6) else 10) or len > end - pos) return error.MalformedMetadata;
            pos += len;
        }
        var count: usize = 0;
        const header_size: usize = if (version == 2) 6 else 10;
        while (pos < end and count < MAX_FIELDS) : (count += 1) {
            try query.check();
            var frame: [10]u8 = @splat(0);
            const available: usize = @intCast(@min(end - pos, header_size));
            if (try self.reader.readAll(frame[0..available], pos) != available) return error.TruncatedMetadata;
            if (frame[0] == 0) break;
            if (available < header_size) {
                self.limited = true;
                break;
            }
            const id = frame[0..if (version == 2) @as(usize, 3) else 4];
            for (id) |ch| if (!std.ascii.isUpper(ch) and !std.ascii.isDigit(ch)) return error.MalformedMetadata;
            const len: u64 = if (version == 2) std.mem.readInt(u24, frame[3..6], .big) else if (version == 4) try synchsafe(frame[4..8]) else std.mem.readInt(u32, frame[4..8], .big);
            pos += header_size;
            if (len == 0 or len > end - pos) return error.TruncatedMetadata;
            const flags = if (version == 2) 0 else frame[9];
            const unsupported = if (version == 3) flags & 0xdf != 0 else flags & 0xbc != 0;
            const comment = std.mem.eql(u8, id, "COMM") or std.mem.eql(u8, id, "COM");
            if (id[0] == 'T' or comment) {
                if (unsupported) {
                    self.limited = true;
                } else if (try self.bytes(pos, @intCast(len), MAX_FIELD)) |raw| {
                    defer self.allocator.free(raw);
                    const used = if (version == 4 and (flags & 2 != 0 or tag_flags & 0x80 != 0)) deunsync(raw) else raw.len;
                    var body: []const u8 = raw[0..used];
                    // Format fields precede text and share frame unsynchronisation.
                    // DLI describes payload bytes before text decoding, never allocation size.
                    const grouped = flags & (if (version == 3) @as(u8, 0x20) else 0x40) != 0;
                    if (grouped) {
                        if (body.len == 0) return error.MalformedMetadata;
                        body = body[1..];
                    }
                    if (version == 4 and flags & 1 != 0) {
                        if (body.len < 4) return error.MalformedMetadata;
                        const declared = try synchsafe(body[0..4]);
                        body = body[4..];
                        if (declared != body.len) return error.MalformedMetadata;
                    }
                    if (body.len < 1 + @as(usize, if (comment) 3 else 0)) return error.MalformedMetadata;
                    const decoded = try decode(self.allocator, body[0], body[if (comment) @as(usize, 4) else 1..]);
                    defer self.allocator.free(decoded);
                    const custom = std.mem.eql(u8, id, "TXXX") or std.mem.eql(u8, id, "TXX");
                    if (custom or comment) {
                        const split = std.mem.indexOfScalar(u8, decoded, 0) orelse return error.MalformedMetadata;
                        try self.value(if (comment) "COMMENT" else decoded[0..split], decoded[split + 1 ..]);
                    } else {
                        const key = if (std.mem.eql(u8, id, "TIT2") or std.mem.eql(u8, id, "TT2") or std.mem.eql(u8, id, "TIT3") or std.mem.eql(u8, id, "TT3")) "TITLE" else if (std.mem.eql(u8, id, "TCON") or std.mem.eql(u8, id, "TCO")) "GENRE" else "ARTIST";
                        try self.value(key, decoded);
                    }
                }
            }
            // Picture and unknown binary frames are skipped by declared length.
            pos += len;
        }
        self.limited = self.limited or count == MAX_FIELDS;
    }

    fn mp4Box(self: *State, pos: u64, end: u64) !?struct { id: [4]u8, payload: u64, next: u64 } {
        if (pos + 8 > end) return null;
        var hdr: [8]u8 = undefined;
        if (try self.reader.readAll(&hdr, pos) != 8) return error.TruncatedMetadata;
        const size32: u64 = std.mem.readInt(u32, hdr[0..4], .big);
        var payload = pos + 8;
        var box_size = size32;
        if (size32 == 1) {
            if (pos + 16 > end) return error.TruncatedMetadata;
            var ext: [8]u8 = undefined;
            if (try self.reader.readAll(&ext, pos + 8) != 8) return error.TruncatedMetadata;
            box_size = std.mem.readInt(u64, &ext, .big);
            payload = pos + 16;
            if (box_size < 16) return error.MalformedMetadata;
        } else if (size32 == 0) {
            box_size = end - pos;
        } else if (size32 < 8) {
            return error.MalformedMetadata;
        }
        const next = std.math.add(u64, pos, box_size) catch return error.MalformedMetadata;
        if (next > end or payload > next) return error.TruncatedMetadata;
        return .{ .id = hdr[4..8].*, .payload = payload, .next = next };
    }

    fn mp4(self: *State) !void {
        var pos: u64 = 0;
        var boxes: usize = 0;
        while (pos < self.reader.size and boxes < MAX_FIELDS) : (boxes += 1) {
            try query.check();
            const box = (try self.mp4Box(pos, self.reader.size)) orelse break;
            if (std.mem.eql(u8, &box.id, "moov")) {
                try self.mp4Container(box.payload, box.next, 0);
            }
            pos = box.next;
        }
        self.limited = self.limited or boxes == MAX_FIELDS;
    }

    fn mp4Container(self: *State, start: u64, end: u64, depth: u8) !void {
        if (depth >= 4) return;
        var pos = start;
        var boxes: usize = 0;
        while (pos < end and boxes < MAX_FIELDS) : (boxes += 1) {
            try query.check();
            const box = (try self.mp4Box(pos, end)) orelse break;
            if (std.mem.eql(u8, &box.id, "udta")) {
                try self.mp4Container(box.payload, box.next, depth + 1);
            } else if (std.mem.eql(u8, &box.id, "meta")) {
                // ISO BMFF `meta` is a FullBox with a 4-byte version/flags header.
                if (box.payload + 4 <= box.next) {
                    try self.mp4Container(box.payload + 4, box.next, depth + 1);
                }
            } else if (std.mem.eql(u8, &box.id, "ilst")) {
                try self.mp4Ilst(box.payload, box.next);
            }
            pos = box.next;
        }
        self.limited = self.limited or boxes == MAX_FIELDS;
    }

    fn mp4Ilst(self: *State, start: u64, end: u64) !void {
        var pos = start;
        var count: usize = 0;
        while (pos < end and count < MAX_FIELDS) : (count += 1) {
            try query.check();
            const atom = (try self.mp4Box(pos, end)) orelse break;
            const key: ?[]const u8 = if (std.mem.eql(u8, &atom.id, "\xa9nam"))
                "TITLE"
            else if (std.mem.eql(u8, &atom.id, "\xa9ART") or std.mem.eql(u8, &atom.id, "aART"))
                "ARTIST"
            else if (std.mem.eql(u8, &atom.id, "\xa9alb"))
                "ALBUM"
            else if (std.mem.eql(u8, &atom.id, "\xa9cmt"))
                "COMMENT"
            else if (std.mem.eql(u8, &atom.id, "\xa9gen"))
                "GENRE"
            else if (std.mem.eql(u8, &atom.id, "desc") or std.mem.eql(u8, &atom.id, "ldes"))
                "DESCRIPTION"
            else if (std.mem.eql(u8, &atom.id, "keyw"))
                "KEYWORDS"
            else
                null;
            if (key) |field| {
                var sub = atom.payload;
                while (sub < atom.next) {
                    const data_box = (try self.mp4Box(sub, atom.next)) orelse break;
                    if (std.mem.eql(u8, &data_box.id, "data") and data_box.payload + 8 <= data_box.next) {
                        var meta: [8]u8 = undefined;
                        if (try self.reader.readAll(&meta, data_box.payload) != 8) return error.TruncatedMetadata;
                        const data_type = std.mem.readInt(u32, meta[0..4], .big);
                        // Type 1 is UTF-8 text in QuickTime/iTunes ilst atoms.
                        if (data_type == 1) {
                            const text_len: usize = @intCast(@min(data_box.next - (data_box.payload + 8), MAX_FIELD));
                            if (text_len > 0) {
                                if (try self.bytes(data_box.payload + 8, text_len, MAX_FIELD)) |raw| {
                                    defer self.allocator.free(raw);
                                    try self.value(field, raw);
                                }
                            }
                        }
                    }
                    sub = data_box.next;
                }
            }
            pos = atom.next;
        }
        self.limited = self.limited or count == MAX_FIELDS;
    }

    fn flac(self: *State) !void {
        var pos: u64 = 4;
        for (0..MAX_FIELDS) |_| {
            var header: [4]u8 = undefined;
            if (try self.reader.readAll(&header, pos) != 4) return error.TruncatedMetadata;
            const size: u64 = std.mem.readInt(u24, header[1..4], .big);
            pos += 4;
            if (pos > self.reader.size or size > self.reader.size - pos) return error.TruncatedMetadata;
            if (header[0] & 0x7f == 4) try self.commentsAt(pos, pos + size);
            if (header[0] & 0x80 != 0) return;
            pos += size;
        }
        self.limited = true;
    }

    fn aiff(self: *State, form_header: [12]u8) !void {
        const form_size: u64 = std.mem.readInt(u32, form_header[4..8], .big);
        if (form_size < 4) return error.MalformedMetadata;
        const form_end = @min(form_size + 8, self.reader.size);
        var pos: u64 = 12;
        var chunks: usize = 0;
        while (pos + 8 <= form_end and chunks < MAX_FIELDS) : (chunks += 1) {
            try query.check();
            var ch: [8]u8 = undefined;
            if (try self.reader.readAll(&ch, pos) != 8) return error.TruncatedMetadata;
            const id = ch[0..4];
            const size: u64 = std.mem.readInt(u32, ch[4..8], .big);
            const payload = pos + 8;
            const next = std.math.add(u64, payload, size + (size & 1)) catch return error.MalformedMetadata;
            if (next > form_end) return error.TruncatedMetadata;
            if (std.mem.eql(u8, id, "NAME") or std.mem.eql(u8, id, "AUTH") or std.mem.eql(u8, id, "ANNO")) {
                if (size > 0) {
                    if (try self.bytes(payload, @intCast(@min(size, MAX_FIELD)), MAX_FIELD)) |raw| {
                        defer self.allocator.free(raw);
                        const text = raw[0 .. std.mem.indexOfScalar(u8, raw, 0) orelse raw.len];
                        const key = if (std.mem.eql(u8, id, "NAME")) "TITLE" else if (std.mem.eql(u8, id, "ANNO")) "COMMENT" else "ARTIST";
                        try self.value(key, text);
                    }
                }
            } else if (std.mem.eql(u8, id, "ID3 ") and size >= 10) {
                var id3_hdr: [10]u8 = undefined;
                if (try self.reader.readAll(&id3_hdr, payload) == 10 and std.mem.eql(u8, id3_hdr[0..3], "ID3")) {
                    const tag_size: usize = @intCast(@min(size, self.remaining));
                    if (tag_size < size) {
                        self.limited = true;
                    } else if (try self.bytes(payload, tag_size, self.remaining)) |raw| {
                        defer self.allocator.free(raw);
                        var nested = self.*;
                        nested.reader.size = raw.len;
                        nested.reader.prefix = raw;
                        nested.remaining = raw.len;
                        try nested.id3(id3_hdr);
                        self.limited = self.limited or nested.limited;
                    }
                }
            }
            pos = next;
        }
        self.limited = self.limited or pos < form_end;
    }

    fn integer(self: *State, pos: *u64, end: u64) !u32 {
        if (pos.* > end or end - pos.* < 4) return error.TruncatedMetadata;
        var bytes_: [4]u8 = undefined;
        if (try self.reader.readAll(&bytes_, pos.*) != 4) return error.TruncatedMetadata;
        pos.* += 4;
        return std.mem.readInt(u32, &bytes_, .little);
    }

    fn commentsAt(self: *State, start: u64, end: u64) !void {
        var pos = start;
        const vendor = try self.integer(&pos, end);
        if (vendor > end - pos) return error.TruncatedMetadata;
        pos += vendor;
        const count = try self.integer(&pos, end);
        for (0..@min(count, MAX_FIELDS)) |_| {
            const len = try self.integer(&pos, end);
            if (len > end - pos) return error.TruncatedMetadata;
            // Read just the field-name prefix before deciding whether to skip
            // a multi-megabyte base64 picture or private binary field.
            var prefix: [128]u8 = undefined;
            const wanted = @min(prefix.len, len);
            if (try self.reader.readAll(prefix[0..wanted], pos) != wanted) return error.TruncatedMetadata;
            if (std.mem.indexOfScalar(u8, prefix[0..wanted], '=')) |split| {
                if (textField(prefix[0..split])) {
                    if (try self.bytes(pos + split + 1, len - split - 1, MAX_FIELD)) |bytes_| {
                        defer self.allocator.free(bytes_);
                        try self.value(prefix[0..split], bytes_);
                    }
                }
            } else self.limited = true;
            pos += len;
        }
        self.limited = self.limited or count > MAX_FIELDS;
    }

    fn ogg(self: *State) !void {
        var pos: u64 = 0;
        var packet: std.ArrayList(u8) = .empty;
        defer packet.deinit(self.allocator);
        var serial: ?u32 = null;
        var sequence: u32 = 0;
        var packet_number: usize = 0;
        for (0..1024) |_| {
            var page: [27]u8 = undefined;
            if (try self.reader.readAll(&page, pos) != page.len) return error.TruncatedMetadata;
            if (!std.mem.eql(u8, page[0..4], "OggS") or page[4] != 0) return error.MalformedMetadata;
            const page_serial = std.mem.readInt(u32, page[14..18], .little);
            const page_sequence = std.mem.readInt(u32, page[18..22], .little);
            if (serial == null) {
                if (page[5] & 2 == 0 or page_sequence != 0) return error.MalformedMetadata;
                serial = page_serial;
            }
            if (serial.? != page_serial or page_sequence != sequence or (page[5] & 1 != 0) != (packet.items.len != 0)) return error.MalformedMetadata;
            sequence +%= 1;
            var lacing: [255]u8 = undefined;
            const segments: usize = page[26];
            pos += page.len;
            if (try self.reader.readAll(lacing[0..segments], pos) != segments) return error.TruncatedMetadata;
            pos += segments;
            for (lacing[0..segments]) |size| {
                if (size > self.remaining) {
                    self.limited = true;
                    return;
                }
                const old = packet.items.len;
                try packet.resize(self.allocator, old + size);
                if (try self.reader.readAll(packet.items[old..], pos) != size) return error.TruncatedMetadata;
                self.remaining -= size;
                pos += size;
                if (size < 255) {
                    if (packet_number == 0) {
                        if (!(std.mem.startsWith(u8, packet.items, "\x01vorbis") or std.mem.startsWith(u8, packet.items, "OpusHead"))) return;
                    } else {
                        const offset: usize = if (std.mem.startsWith(u8, packet.items, "\x03vorbis")) 7 else if (std.mem.startsWith(u8, packet.items, "OpusTags")) 8 else return error.MalformedMetadata;
                        // Reuse the bounded positional parser against this packet.
                        var nested = self.*;
                        nested.reader = .{ .handle = self.reader.handle, .io = self.reader.io, .size = packet.items.len, .prefix = packet.items, .cancel = self.reader.cancel };
                        nested.remaining = packet.items.len;
                        try nested.commentsAt(offset, packet.items.len);
                        self.limited = self.limited or nested.limited;
                        return;
                    }
                    packet.clearRetainingCapacity();
                    packet_number += 1;
                }
            }
            if (pos >= self.reader.size) return error.TruncatedMetadata;
        }
        self.limited = true;
    }
};

fn keyEquals(key: []const u8, wanted: []const u8) bool {
    const local = if (std.mem.indexOfScalar(u8, key, ':')) |i| key[i + 1 ..] else key;
    const stripped = if (std.ascii.startsWithIgnoreCase(local, "SM_")) local[3..] else if (std.ascii.startsWithIgnoreCase(local, "ASWG_")) local[5..] else local;
    return std.ascii.eqlIgnoreCase(stripped, wanted);
}

fn descriptive(key: []const u8) bool {
    for ([_][]const u8{ "TITLE", "DESCRIPTION", "COMMENT", "KEYWORDS", "SUBJECT", "NOTES", "FXNAME" }) |field| if (keyEquals(key, field)) return true;
    return false;
}

fn textField(key: []const u8) bool {
    if (descriptive(key)) return true;
    for ([_][]const u8{ "ARTIST", "ALBUM", "GENRE", "CATEGORY", "SUBCATEGORY", "CATID", "DESIGNER", "LIBRARY", "VENDOR", "SOURCE", "LOCATION", "RECORDIST", "MANUFACTURER", "MICROPHONE", "CREATORID", "SOURCEID", "USERCATEGORY" }) |field| if (keyEquals(key, field)) return true;
    return false;
}

fn synchsafe(bytes_: *const [4]u8) !u32 {
    var n: u32 = 0;
    for (bytes_) |b| {
        if (b & 0x80 != 0) return error.MalformedMetadata;
        n = (n << 7) | b;
    }
    return n;
}

fn deunsync(bytes_: []u8) usize {
    var used: usize = 0;
    var prev: u8 = 0;
    for (bytes_) |b| {
        if (b == 0 and prev == 255) {
            prev = 0;
            continue;
        }
        bytes_[used] = b;
        used += 1;
        prev = b;
    }
    return used;
}

fn decode(allocator: std.mem.Allocator, encoding: u8, bytes_: []const u8) ![]u8 {
    if (encoding == 3) {
        if (!std.unicode.utf8ValidateSlice(bytes_)) return error.MalformedMetadata;
        return allocator.dupe(u8, bytes_);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (encoding == 0) {
        for (bytes_) |b| try appendScalar(allocator, &out, b);
    } else if (encoding == 1 or encoding == 2) {
        var endian: std.builtin.Endian = .big;
        var pos: usize = 0;
        if (encoding == 1) {
            if (bytes_.len < 2) return error.MalformedMetadata;
            endian = if (std.mem.eql(u8, bytes_[0..2], "\xff\xfe")) .little else if (std.mem.eql(u8, bytes_[0..2], "\xfe\xff")) .big else return error.MalformedMetadata;
            pos = 2;
        }
        if ((bytes_.len - pos) % 2 != 0) return error.MalformedMetadata;
        while (pos < bytes_.len) {
            const first = std.mem.readInt(u16, bytes_[pos..][0..2], endian);
            pos += 2;
            var scalar: u21 = first;
            if (first >= 0xd800 and first <= 0xdbff) {
                if (bytes_.len - pos < 2) return error.MalformedMetadata;
                const second = std.mem.readInt(u16, bytes_[pos..][0..2], endian);
                if (second < 0xdc00 or second > 0xdfff) return error.MalformedMetadata;
                pos += 2;
                scalar = 0x10000 + (@as(u21, first - 0xd800) << 10) + second - 0xdc00;
            }
            if (scalar != 0xfeff) try appendScalar(allocator, &out, scalar);
        }
    } else return error.MalformedMetadata;
    return out.toOwnedSlice(allocator);
}

fn appendScalar(allocator: std.mem.Allocator, out: *std.ArrayList(u8), scalar: u21) !void {
    var encoded: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(scalar, &encoded) catch return error.MalformedMetadata;
    try out.appendSlice(allocator, encoded[0..n]);
}

test "ID3 Unicode encodings and field names keep descriptive values" {
    const a = std.testing.allocator;
    const latin = try decode(a, 0, "caf\xe9");
    defer a.free(latin);
    try std.testing.expectEqualStrings("café", latin);
    const utf16 = try decode(a, 1, "\xff\xfe\x71\x67\xac\x4e\x00\x00\x3d\xd8\x00\xde");
    defer a.free(utf16);
    try std.testing.expectEqualStrings("東京\x00😀", utf16);
    try std.testing.expectError(error.MalformedMetadata, decode(a, 2, "\xd8\x00"));
    try std.testing.expect(descriptive("ASWG_fxName"));
    try std.testing.expect(descriptive("SM_Description"));
    try std.testing.expect(!textField("METADATA_BLOCK_PICTURE"));
}
