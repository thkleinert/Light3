--[[----------------------------------------------------------------------------
VideoTools.lua
Video helpers for Light3: re-encode a rendered video with macOS avconvert, and
read a video's display size from its MP4/MOV track header.

Lightroom's own H.264 export presets are fixed and bitrate-heavy (Medium gives
640 px at ~7 Mbit/s). avconvert ships with macOS and uses the system's
AVFoundation encoder: same resolution class at a fraction of the size, a
fast-start file (playable while it downloads), and privacy-sensitive metadata
such as location stripped.
------------------------------------------------------------------------------]]

local VideoTools = {}

local AVCONVERT = '/usr/bin/avconvert'
local MIN_SAVING = 0.9   -- keep the rendition unless the re-encode is 10% smaller

-- Presets offered in the settings dialog. avconvert never upscales: a source
-- smaller than the preset keeps its size and is only re-encoded.
VideoTools.PRESETS = {
  { title = '960×540 (H.264)',   value = 'Preset960x540' },
  { title = '1280×720 (H.264)',  value = 'Preset1280x720' },
  { title = '1920×1080 (H.264)', value = 'Preset1920x1080' },
  { title = '1920×1080 (HEVC)',  value = 'PresetHEVC1920x1080' },
}
VideoTools.DEFAULT_PRESET = 'Preset1280x720'

local function shellQuote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function fileSize(path)
  local f = io.open(path, 'rb')
  if not f then return nil end
  local size = f:seek('end')
  f:close()
  return size
end

-- Re-encode `sourcePath` with avconvert. Must run inside an LrTasks task.
-- Returns the path of the smaller file to upload: the re-encoded one, or
-- `sourcePath` itself when avconvert is unavailable, fails, or would save less
-- than 10%. The second return value explains a fallback (nil on success).
--
-- The re-encode is written to a folder of its own, so it can never clash with
-- another rendition of the same run, and is named after the rendition with an
-- .mp4 extension: IMG_1.mp4 stays IMG_1.mp4 (the S3 key does not change).
-- A source in another container keeps its extension in the name, so that
-- IMG_1.MOV and IMG_1.MP4 from the same folder cannot end up on one key:
-- IMG_1.MOV becomes IMG_1_MOV.mp4. Remove the file with VideoTools.cleanup
-- once it is uploaded.
function VideoTools.compress(sourcePath, preset)
  local LrFileUtils = import 'LrFileUtils'
  local LrPathUtils = import 'LrPathUtils'
  local LrTasks     = import 'LrTasks'

  if not LrFileUtils.exists(AVCONVERT) then
    return sourcePath, 'avconvert not found (requires macOS)'
  end

  local ext  = LrPathUtils.extension(sourcePath) or ''
  local name = LrPathUtils.removeExtension(LrPathUtils.leafName(sourcePath))
  if ext:lower() ~= 'mp4' then
    name = name .. '_' .. (ext ~= '' and ext:upper() or 'VIDEO')
  end

  local dir = LrFileUtils.chooseUniqueFileName(
    LrPathUtils.child(LrPathUtils.getStandardFilePath('temp'), 'light3-video'))
  LrFileUtils.createAllDirectories(dir)
  local output = LrPathUtils.child(dir, name .. '.mp4')

  local cmd = string.format('%s --preset %s --source %s --output %s --replace',
    AVCONVERT, shellQuote(preset or VideoTools.DEFAULT_PRESET),
    shellQuote(sourcePath), shellQuote(output))

  local status = LrTasks.execute(cmd)
  local outSize, inSize = fileSize(output), fileSize(sourcePath)
  if status ~= 0 or not outSize or outSize == 0 then
    LrFileUtils.delete(dir)
    return sourcePath, 'avconvert failed (exit ' .. tostring(status) .. ')'
  end
  -- A second lossy encode is only worth it if it saves a real amount.
  if inSize and outSize > inSize * MIN_SAVING then
    LrFileUtils.delete(dir)
    return sourcePath, 'already efficiently encoded'
  end
  return output, nil
end

-- Delete a file returned by VideoTools.compress, with its folder. Does nothing
-- for any other path (such as the rendition itself).
function VideoTools.cleanup(path)
  local LrFileUtils = import 'LrFileUtils'
  local LrPathUtils = import 'LrPathUtils'
  local dir = path and LrPathUtils.parent(path)
  if dir and LrPathUtils.leafName(dir):match('^light3%-video') then
    LrFileUtils.delete(dir)
  end
end

-- ---------------------------------------------------------------------------
-- Display size from the track header (tkhd box)
-- ---------------------------------------------------------------------------

local function u32(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  return ((a * 256 + b) * 256 + c) * 256 + d
end

local function s32(s, i)
  local n = u32(s, i)
  if n >= 2147483648 then n = n - 4294967296 end
  return n
end

local CONTAINERS = { moov = true, trak = true }

-- Returns width, height of the first video track as displayed (rotation
-- applied), or nil. Works on any MP4/MOV file; does not need Lightroom.
function VideoTools.dimensions(path)
  local f = io.open(path, 'rb')
  if not f then return nil end
  local fileEnd = f:seek('end')

  local function walk(start, stop)
    local pos = start
    while pos + 8 <= stop do
      f:seek('set', pos)
      local header = f:read(8)
      if not header or #header < 8 then return nil end
      local size, kind, headerLen = u32(header, 1), header:sub(5, 8), 8
      if size == 1 then
        local ext = f:read(8)
        if not ext or #ext < 8 then return nil end
        size = u32(ext, 1) * 4294967296 + u32(ext, 5)
        headerLen = 16
      elseif size == 0 then
        size = stop - pos
      end
      if size < headerLen then return nil end
      local body, boxEnd = pos + headerLen, pos + size

      if CONTAINERS[kind] then
        local w, h = walk(body, boxEnd)
        if w then return w, h end
      elseif kind == 'tkhd' then
        f:seek('set', body)
        local version = f:read(1):byte()
        -- flags(3), times + track id + reserved + duration (20 or 32),
        -- reserved(8), layer/alt group/volume/reserved(8)
        local skip = 3 + (version == 1 and 32 or 20) + 8 + 8
        f:seek('set', body + 1 + skip)
        local m = f:read(44)
        if not m or #m < 44 then return nil end
        local a, b, c, d = s32(m, 1), s32(m, 5), s32(m, 13), s32(m, 17)
        local w = math.floor(u32(m, 37) / 65536)
        local h = math.floor(u32(m, 41) / 65536)
        if w > 0 and h > 0 then          -- audio tracks are 0×0
          if a == 0 and d == 0 and b ~= 0 and c ~= 0 then
            w, h = h, w                   -- rotated 90° / 270°
          end
          return w, h
        end
      end
      pos = boxEnd
    end
    return nil
  end

  local ok, w, h = pcall(walk, 0, fileEnd)
  f:close()
  if ok and w then return w, h end
  return nil
end

return VideoTools
