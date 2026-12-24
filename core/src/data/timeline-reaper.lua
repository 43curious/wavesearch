-- Runs in REAPER as a ReaScript. `clips` is defined above it.
-- Places the clips one after another at the edit cursor, on the selected track.
reaper.Undo_BeginBlock()
local track = reaper.GetSelectedTrack(0, 0)
if not track then
    local index = reaper.CountTracks(0)
    reaper.InsertTrackAtIndex(index, true)
    track = reaper.GetTrack(0, index)
end
local position = reaper.GetCursorPosition()
for _, clip in ipairs(clips) do
    local source = reaper.PCM_Source_CreateFromFile(clip.path)
    if source then
        local length = clip.stop > 0 and clip.stop - clip.start or reaper.GetMediaSourceLength(source)
        local item = reaper.AddMediaItemToTrack(track)
        local take = reaper.AddTakeToMediaItem(item)
        reaper.SetMediaItemTake_Source(take, source)
        reaper.GetSetMediaItemTakeInfo_String(take, "P_NAME", clip.path:match("[^/\\]+$"), true)
        reaper.SetMediaItemTakeInfo_Value(take, "D_STARTOFFS", clip.start)
        reaper.SetMediaItemInfo_Value(item, "D_POSITION", position)
        reaper.SetMediaItemInfo_Value(item, "D_LENGTH", length)
        position = position + length
    end
end
reaper.SetEditCurPos(position, true, false)
reaper.Main_OnCommand(40047, 0) -- Build missing peaks.
reaper.UpdateArrange()
reaper.Undo_EndBlock("Insert from WaveSearch", -1)
