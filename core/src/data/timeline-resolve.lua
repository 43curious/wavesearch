-- Runs in DaVinci Resolve's script interpreter. `clips` is defined above it.
-- Places the clips one after another at the playhead, on a free audio track.
local function finish(status)
    print("WAVESEARCH " .. status)
    os.exit(0)
end

local resolve = Resolve()
if not resolve then finish("not-connected") end
local manager = resolve:GetProjectManager()
local project = manager and manager:GetCurrentProject()
if not project or project:GetTimelineCount() == 0 then finish("no-timeline") end
local timeline = project:GetCurrentTimeline()
if not timeline then finish("no-timeline") end

local rate = tonumber(timeline:GetSetting("timelineFrameRate"))
-- Drop-frame timecode skips two numbers per 30 fps every minute but the tenth.
local function frames(timecode)
    local h, m, s, separator, f = timecode:match("(%d+):(%d+):(%d+)([:;])(%d+)")
    local nominal = math.floor(rate + 0.5)
    local minutes = h * 60 + m
    local count = (minutes * 60 + s) * nominal + f
    if separator == ";" then count = count - 2 * nominal / 30 * (minutes - math.floor(minutes / 10)) end
    return count
end

local pool = project:GetMediaPool()

local start = frames(timeline:GetCurrentTimecode())
local finishAt, channels = start, 1
for _, clip in ipairs(clips) do
    local items = pool:ImportMedia({ clip.path }) -- Returns the existing item when there is one.
    clip.item = items and items[1]
    if not clip.item then finish("import-failed") end
    channels = math.max(channels, tonumber(clip.item:GetClipProperty("Audio Ch")) or 2)
    if clip.stop > 0 then
        clip.first = math.floor(clip.start * rate + 0.5)
        clip.last = math.max(clip.first + 1, math.floor(clip.stop * rate + 0.5))
    else
        clip.first, clip.last = 0, math.max(1, frames(clip.item:GetClipProperty("Duration")))
    end
    clip.at = finishAt
    finishAt = finishAt + clip.last - clip.first
end

local format = ({ "stereo", "stereo", nil, "quad", nil, "5.1", nil, "7.1" })[channels] or ("adaptive_" .. math.min(channels, 36))
local function free(index)
    if timeline:GetIsTrackLocked("audio", index) or timeline:GetTrackSubType("audio", index) ~= format then return false end
    for _, item in ipairs(timeline:GetItemListInTrack("audio", index) or {}) do
        if item:GetStart() < finishAt and item:GetEnd() > start then return false end
    end
    return true
end
local track
for index = 1, timeline:GetTrackCount("audio") do
    if free(index) then track = index break end
end
if not track then
    if not timeline:AddTrack("audio", format) then finish("track-failed") end
    track = timeline:GetTrackCount("audio")
end

for _, clip in ipairs(clips) do
    local info = { mediaPoolItem = clip.item, mediaType = 2, trackIndex = track, recordFrame = clip.at }
    if clip.stop > 0 then info.startFrame, info.endFrame = clip.first, clip.last end
    local added = pool:AppendToTimeline({ info })
    if not added or not added[1] then finish("insert-failed") end
end
finish("ok")
