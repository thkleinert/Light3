--[[----------------------------------------------------------------------------
S3PublishSupport.lua
Publish service provider for Light3 — handles Lightroom publish lifecycle.
------------------------------------------------------------------------------]]

local LrApplication   = import 'LrApplication'
local LrColor         = import 'LrColor'
local LrDialogs       = import 'LrDialogs'
local LrErrors        = import 'LrErrors'
local LrPathUtils     = import 'LrPathUtils'
local LrStringUtils   = import 'LrStringUtils'
local LrTasks         = import 'LrTasks'
local LrView          = import 'LrView'

local S3Upload   = require 'S3Upload'
local VideoTools = require 'VideoTools'

-- Path to the signing helper bundled inside the plugin folder
local signingHelperPath = LrPathUtils.child(_PLUGIN.path, 'light3-sign')

local updateOrderJson  -- forward declaration; defined after processRenderedPhotos


-- ---------------------------------------------------------------------------
-- Collection path helper
-- ---------------------------------------------------------------------------

-- Walk the parent chain of a published collection and return the full
-- slash-separated path of collection set names, e.g. "Travel/2024/Summer".
-- Stops when getParent() fails or returns something without getParent itself
-- (i.e. the publish service root).
local function collectionSetPath(collection)
  local parts = {}
  local node  = collection

  while true do
    local parent = node:getParent()
    if parent == nil or parent:type() ~= 'LrPublishedCollectionSet' then break end
    local name = parent:getName():gsub('[^%w%-_ ]', '_')
    if name ~= '' then
      table.insert(parts, 1, name)
    end
    node = parent
  end

  return table.concat(parts, '/')
end

-- ---------------------------------------------------------------------------
-- Full path of a collection within the service, e.g. 'Collections/Metropolitan'.
-- Names the manifest, and in nested mode is also the image prefix.
-- ---------------------------------------------------------------------------

local function collectionPathFor(collection)
  if not collection then return '' end
  local setPath = collectionSetPath(collection)
  local name    = (collection:getName() or ''):gsub('[^%w%-_ ]', '_')
  if setPath ~= '' and name ~= '' then return setPath .. '/' .. name end
  return name ~= '' and name or setPath
end

-- Same, rebuilt from the `info` table handed to collection callbacks, which
-- carries `parents` and `name` rather than a collection object.
local function collectionPathFromInfo(info)
  if not info then return '' end
  local parts = {}
  for _, parent in ipairs(info.parents or {}) do
    local n = (parent.name or ''):gsub('[^%w%-_ ]', '_')
    if n ~= '' then table.insert(parts, n) end
  end
  local n = (info.name or ''):gsub('[^%w%-_ ]', '_')
  if n ~= '' then table.insert(parts, n) end
  return table.concat(parts, '/')
end

-- ---------------------------------------------------------------------------
-- Where images and the manifest live. Returns imagePrefix, manifestKey.
--
--   nested (default) images  <keyPrefix><collectionPath>/
--                    manifest <keyPrefix><collectionPath>/order.json
--
--   flat             images  <keyPrefix>
--                    manifest <manifestPrefix><collectionPath>.json
--
-- Flat storage keeps one object per photo no matter how many collections use
-- it, so the manifest cannot live alongside the images - every collection
-- would write to the same key.
-- ---------------------------------------------------------------------------

local function storageLayout(settings, collectionPath)
  local keyPrefix = LrStringUtils.trimWhitespace(settings.keyPrefix or '')
  if keyPrefix ~= '' and keyPrefix:sub(-1) ~= '/' then
    keyPrefix = keyPrefix .. '/'
  end

  if settings.flatStorage then
    local manifestPrefix = LrStringUtils.trimWhitespace(settings.manifestPrefix or '')
    if manifestPrefix == '' then manifestPrefix = 'manifests/' end
    if manifestPrefix:sub(-1) ~= '/' then manifestPrefix = manifestPrefix .. '/' end
    local name = collectionPath ~= '' and collectionPath or 'collection'
    return keyPrefix, manifestPrefix .. name .. '.json'
  end

  local imagePrefix = keyPrefix
  if collectionPath ~= '' then imagePrefix = imagePrefix .. collectionPath .. '/' end
  return imagePrefix, imagePrefix .. 'order.json'
end

-- ---------------------------------------------------------------------------
-- Filename template engine
-- ---------------------------------------------------------------------------

-- Pad a number to at least `width` digits with leading zeros
local function zeroPad(n, width)
  local s = tostring(n)
  while #s < width do s = '0' .. s end
  return s
end

-- Apply a naming template to produce a filename (without extension).
-- Supported tokens:
--   <sequence>    zero-padded position in the current publish run
--   <collection>  sanitised collection name
--   <file>        original filename without extension
--   <uuid>        Lightroom's permanent internal photo UUID (stable across reorders)
local function applyTemplate(template, index, total, basename, collectionName, uuid)
  local width  = math.max(5, #tostring(total))
  local safe   = (collectionName and collectionName ~= '') and collectionName or 'photo'
  local result = template
  result = result:gsub('<sequence>',   zeroPad(index, width))
  result = result:gsub('<collection>', safe)
  result = result:gsub('<file>',       basename)
  result = result:gsub('<uuid>',       uuid or 'nouuid')
  return result
end

-- Build the final S3 filename from settings + context
local function buildFilename(template, index, total, localPath, collectionName, uuid)
  local ext      = LrPathUtils.extension(localPath)
  local basename = LrPathUtils.removeExtension(LrPathUtils.leafName(localPath))
  local dotExt   = (ext and ext ~= '') and ('.' .. ext) or ''
  local tpl      = (template and template ~= '') and template or '<file>'
  return applyTemplate(tpl, index, total, basename, collectionName, uuid) .. dotExt
end

-- ---------------------------------------------------------------------------
-- Settings UI
-- ---------------------------------------------------------------------------

local function sectionsForTopOfDialog(f, propertyTable)
  local bind = LrView.bind

  -- Helper: append a token to the template field
  local function insertToken(token)
    propertyTable.fileNamingTemplate =
      (propertyTable.fileNamingTemplate or '') .. token
  end

  return {
    {
      title = 'Light3',
      synopsis = bind 'endpoint',

      f:column {
        spacing = f:label_spacing(),

        -- Endpoint
        f:row {
          f:static_text { title = 'Endpoint URL', width = 120 },
          f:edit_field {
            value = bind 'endpoint',
            width_in_chars = 40,
            placeholder_string = 'https://<account>.r2.cloudflarestorage.com',
          },
        },

        -- Bucket
        f:row {
          f:static_text { title = 'Bucket', width = 120 },
          f:edit_field {
            value = bind 'bucket',
            width_in_chars = 30,
            placeholder_string = 'my-photos',
          },
        },

        -- Region
        f:row {
          f:static_text { title = 'Region', width = 120 },
          f:edit_field {
            value = bind 'region',
            width_in_chars = 20,
            placeholder_string = 'auto  (R2) or us-east-1 (S3)',
          },
        },

        -- Access Key
        f:row {
          f:static_text { title = 'Access Key ID', width = 120 },
          f:edit_field {
            value = bind 'accessKeyId',
            width_in_chars = 30,
          },
        },

        -- Secret Key
        f:row {
          f:static_text { title = 'Secret Access Key', width = 120 },
          f:password_field {
            value = bind 'secretAccessKey',
            width_in_chars = 30,
          },
        },

        -- Key prefix (path inside bucket)
        f:row {
          f:static_text { title = 'Key prefix', width = 120 },
          f:edit_field {
            value = bind 'keyPrefix',
            width_in_chars = 30,
            placeholder_string = 'galleries/  (optional)',
          },
        },

        -- Flat storage
        f:row {
          f:static_text { title = '', width = 120 },
          f:checkbox {
            title = 'Store all images in one prefix (flat)',
            value = bind 'flatStorage',
          },
        },
        f:row {
          f:static_text { title = 'Manifest prefix', width = 120 },
          f:edit_field {
            value = bind 'manifestPrefix',
            width_in_chars = 30,
            placeholder_string = 'manifests/',
            enabled = bind 'flatStorage',
          },
        },

        -- Video re-encoding
        f:separator { fill_horizontal = 1 },
        f:row {
          f:static_text { title = 'Videos', width = 120 },
          f:checkbox {
            title = 'Re-encode with avconvert before upload (macOS)',
            value = bind 'compressVideos',
          },
        },
        f:row {
          f:static_text { title = 'Video size', width = 120 },
          f:popup_menu {
            value   = bind 'videoPreset',
            items   = VideoTools.PRESETS,
            enabled = bind 'compressVideos',
          },
        },
        f:row {
          f:static_text { title = '', width = 120 },
          f:static_text {
            title      = 'Much smaller than Lightroom\'s video presets; never upscales. Location metadata is removed.',
            text_color = LrColor(0.5, 0.5, 0.5),
            fill_horizontal = 1,
          },
        },

        -- File naming template
        f:separator { fill_horizontal = 1 },
        f:row {
          f:static_text { title = 'File naming', width = 120 },
          f:edit_field {
            value           = bind 'fileNamingTemplate',
            width_in_chars  = 30,
            placeholder_string = '<file>',
          },
        },
        f:row {
          f:static_text { title = '', width = 120 },
          f:push_button {
            title  = '<sequence>',
            action = function() insertToken('<sequence>') end,
          },
          f:push_button {
            title  = '<collection>',
            action = function() insertToken('<collection>') end,
          },
          f:push_button {
            title  = '<file>',
            action = function() insertToken('<file>') end,
          },
          f:push_button {
            title  = '<uuid>',
            action = function() insertToken('<uuid>') end,
          },
        },
        f:row {
          f:static_text { title = '', width = 120 },
          f:static_text {
            title      = '<sequence> = 00001   <collection> = GalleryName   <file> = DSC_0042   <uuid> = 4FE7F02E…',
            text_color = LrColor(0.5, 0.5, 0.5),
            fill_horizontal = 1,
          },
        },

      },
    },
  }
end

-- ---------------------------------------------------------------------------
-- Validate settings before export
-- ---------------------------------------------------------------------------

local function validateSettings(propertyTable)
  if LrStringUtils.trimWhitespace(propertyTable.endpoint or '') == '' then
    return false, 'Endpoint URL is required.'
  end
  if LrStringUtils.trimWhitespace(propertyTable.bucket or '') == '' then
    return false, 'Bucket name is required.'
  end
  if LrStringUtils.trimWhitespace(propertyTable.accessKeyId or '') == '' then
    return false, 'Access Key ID is required.'
  end
  if LrStringUtils.trimWhitespace(propertyTable.secretAccessKey or '') == '' then
    return false, 'Secret Access Key is required.'
  end
  return true
end

-- ---------------------------------------------------------------------------
-- Process rendered photos (core publish step)
-- ---------------------------------------------------------------------------

local function processRenderedPhotos(functionContext, exportContext)
  local exportSession  = exportContext.exportSession
  local exportSettings = exportContext.propertyTable
  local nPhotos        = exportSession:countRenditions()

  local progressScope = exportContext:configureProgress {
    title = string.format('Uploading %d photo(s) to S3…', nPhotos),
  }

  -- Validate settings
  local ok, err = validateSettings(exportSettings)
  if not ok then
    LrErrors.throwUserError(err)
  end

  local bucket      = LrStringUtils.trimWhitespace(exportSettings.bucket)
  local fileNamingTemplate = exportSettings.fileNamingTemplate or '<file>'

  local pubCollection  = exportContext.publishedCollection
  local collectionPath = collectionPathFor(pubCollection)
  local collectionName = collectionPath:match('([^/]+)$') or ''
  local keyPrefix, manifestKey = storageLayout(exportSettings, collectionPath)

  -- Where the manifest was last written, before this run re-records it: after
  -- a rename it still holds the video sizes (order.json "media").
  local previousManifestKey
  local okPrev, previousPath = pcall(function() return pubCollection and pubCollection:getRemoteId() end)
  if okPrev and type(previousPath) == 'string' and previousPath ~= '' and previousPath ~= collectionPath then
    local _, key = storageLayout(exportSettings, previousPath)
    previousManifestKey = key
  end

  -- Record the collection path as the remote collection id so the sort-order
  -- callback can find the manifest without rebuilding the path from `info`.
  pcall(function() exportSession:recordRemoteCollectionId(collectionPath) end)

  -- Collect render-loop order and key renames for updateOrderJson
  local renderedKeys = {}
  local keyRenames   = {}   -- { [oldKey] = newKey } for photos whose key changed
  local uuidToNewKey = {}   -- { [uuid]   = newKey } for photos rendered this session
  local renderedMedia = {}  -- { [key] = { w = , h = } } for videos rendered this session
  local replacedKeys  = {}  -- old keys of photos uploaded under a new key this session
  local warnedVideo   = false

  for i, rendition in exportSession:renditions { stopIfCanceled = true } do
    progressScope:setPortionComplete(i - 1, nPhotos)

    local success, pathOrMessage = rendition:waitForRender()
    if progressScope:isCanceled() then break end

    if success then
      local localPath = pathOrMessage
      local uuid      = (rendition.photo and rendition.photo:getRawMetadata('uuid')) or 'nouuid'
      local isVideo   = rendition.photo and rendition.photo:getRawMetadata('isVideo')

      if isVideo and exportSettings.compressVideos then
        progressScope:setCaption('Re-encoding ' .. LrPathUtils.leafName(localPath))
        local note
        localPath, note = VideoTools.compress(localPath, exportSettings.videoPreset)
        if note and not warnedVideo then
          warnedVideo = true
          LrDialogs.showBezel('Light3: video uploaded as rendered (' .. note .. ')')
        end
      end
      local filename  = buildFilename(fileNamingTemplate, i, nPhotos, localPath, collectionName, uuid)
      local key       = keyPrefix .. filename

      -- Track if this photo had a different key in the previous publish
      local oldKey = rendition.publishedPhotoId
      if oldKey and oldKey ~= '' and oldKey ~= key then
        keyRenames[oldKey] = key
      end

      if uuid ~= 'nouuid' then uuidToNewKey[uuid] = key end
      table.insert(renderedKeys, key)

      -- Record the display size so a site can lay out the video without
      -- downloading it (order.json "media").
      if isVideo then
        local w, h = VideoTools.dimensions(localPath)
        if w then renderedMedia[key] = { w = w, h = h } end
      end

      progressScope:setCaption('Uploading ' .. filename)

      local uploadOk, uploadErr = S3Upload.upload {
        localPath         = localPath,
        key               = key,
        endpoint          = exportSettings.endpoint,
        bucket            = bucket,
        region            = exportSettings.region or 'auto',
        accessKeyId       = exportSettings.accessKeyId,
        secretAccessKey   = exportSettings.secretAccessKey,
        signingHelperPath = signingHelperPath,
      }

      VideoTools.cleanup(localPath)

      if uploadOk then
        rendition:recordPublishedPhotoId(key)
        rendition:recordPublishedPhotoUrl(
          exportSettings.endpoint .. '/' .. bucket .. '/' .. key
        )
        if oldKey and oldKey ~= '' and oldKey ~= key then
          table.insert(replacedKeys, oldKey)
        end
      else
        rendition:uploadFailed(uploadErr or 'Upload failed')
      end
    else
      rendition:uploadFailed(pathOrMessage)
    end
  end

  -- A photo uploaded under a new key (a video re-encoded to .mp4, a changed
  -- naming template, a renamed collection) leaves its old object behind.
  -- In nested storage that object belongs to this collection alone, so remove
  -- it - unless another photo now uses the key, as when <sequence> names swap.
  if #replacedKeys > 0 and not exportSettings.flatStorage then
    local inUse = {}
    for _, key in ipairs(renderedKeys) do inUse[key] = true end
    for _, pubPhoto in ipairs((pubCollection and pubCollection:getPublishedPhotos()) or {}) do
      local photo = type(pubPhoto.getPhoto) == 'function' and pubPhoto:getPhoto()
      local uuid  = photo and photo:getRawMetadata('uuid')
      local remoteId = pubPhoto:getRemoteId()
      if remoteId and remoteId ~= '' and not (uuid and uuidToNewKey[uuid]) then
        inUse[remoteId] = true
      end
    end
    for _, oldKey in ipairs(replacedKeys) do
      if not inUse[oldKey] then
        S3Upload.delete {
          key               = oldKey,
          endpoint          = exportSettings.endpoint,
          bucket            = bucket,
          region            = exportSettings.region or 'auto',
          accessKeyId       = exportSettings.accessKeyId,
          secretAccessKey   = exportSettings.secretAccessKey,
          signingHelperPath = signingHelperPath,
        }
      end
    end
  end

  if not progressScope:isCanceled() and #renderedKeys > 0 then
    updateOrderJson(exportSettings, manifestKey, collectionName, renderedKeys, keyRenames, uuidToNewKey, pubCollection, renderedMedia, previousManifestKey)
  end

  progressScope:done()
end

-- ---------------------------------------------------------------------------
-- order.json
--
--   {"collection": "...", "prefix": "...", "photos": [key, ...],
--    "media": {key: {"w": 1280, "h": 720}, ...}}
--
-- "media" holds the display size of videos (photos carry their own), so a site
-- can lay a video out without downloading it. It is optional and only lists
-- keys that are also in "photos".
-- ---------------------------------------------------------------------------

local function jsonString(s)
  return '"' .. tostring(s):gsub('\\', '\\\\'):gsub('"', '\\"') .. '"'
end

-- Read one JSON string starting at the opening quote at `i`. Returns the
-- unescaped string and the index after the closing quote, or nil.
local JSON_ESCAPES = { ['"'] = '"', ['\\'] = '\\', ['/'] = '/', b = '\b', f = '\f', n = '\n', r = '\r', t = '\t' }
local function readJsonString(text, i)
  if text:sub(i, i) ~= '"' then return nil end
  local out, pos = {}, i + 1
  while pos <= #text do
    local c = text:sub(pos, pos)
    if c == '"' then
      return table.concat(out), pos + 1
    elseif c == '\\' then
      local e = text:sub(pos + 1, pos + 1)
      if e == 'u' then
        local code = tonumber(text:sub(pos + 2, pos + 5), 16)
        if not code then return nil end
        -- Light3 never writes \u escapes; keep ASCII, drop anything else.
        if code < 128 then table.insert(out, string.char(code)) end
        pos = pos + 6
      elseif JSON_ESCAPES[e] then
        table.insert(out, JSON_ESCAPES[e])
        pos = pos + 2
      else
        return nil
      end
    else
      table.insert(out, c)
      pos = pos + 1
    end
  end
  return nil
end

-- Parse the "media" map out of an existing order.json. Walks the object
-- string by string, so braces or quotes inside keys do not upset it.
local function parseMedia(orderJson)
  local media = {}
  if not orderJson then return media end
  local _, afterLabel = orderJson:find('"media"%s*:%s*{')
  if not afterLabel then return media end
  local pos = afterLabel + 1
  while true do
    pos = orderJson:find('[^%s,]', pos)
    if not pos or orderJson:sub(pos, pos) == '}' then break end
    local key, nextPos = readJsonString(orderJson, pos)
    if not key then break end
    local w, h, stop = orderJson:match('^%s*:%s*{%s*"w"%s*:%s*(%d+)%s*,%s*"h"%s*:%s*(%d+)%s*}()', nextPos)
    if not w then break end
    media[key] = { w = tonumber(w), h = tonumber(h) }
    pos = stop
  end
  return media
end

-- Read the "media" map of the manifest at `manifestKey`. Returns the map
-- (empty when there is no manifest yet), or nil and a message when the
-- manifest could not be read - then it must not be rewritten, or the sizes of
-- every video not rendered in this run would be lost.
local function readManifestMedia(publishSettings, manifestKey)
  if not manifestKey or manifestKey == '' then return {} end
  local orderJson, status = S3Upload.getContent {
    key               = manifestKey,
    endpoint          = publishSettings.endpoint,
    bucket            = publishSettings.bucket,
    region            = publishSettings.region or 'auto',
    accessKeyId       = publishSettings.accessKeyId,
    secretAccessKey   = publishSettings.secretAccessKey,
    signingHelperPath = signingHelperPath,
  }
  if orderJson then return parseMedia(orderJson) end
  if status == 404 then return {} end
  return nil, string.format('Could not read %s (HTTP %s), so it was not rewritten. '
    .. 'Use Publish Now on the collection to try again.', manifestKey, tostring(status or 'error'))
end

-- The sizes to carry over: from the manifest at `manifestKey`, or - when there
-- is none yet, as after a rename - from the one at `fallbackKey`.
local function loadMedia(publishSettings, manifestKey, fallbackKey)
  local media, err = readManifestMedia(publishSettings, manifestKey)
  if media and next(media) == nil and fallbackKey and fallbackKey ~= manifestKey then
    local older = readManifestMedia(publishSettings, fallbackKey)
    if older then media = older end
  end
  return media, err
end

-- Write an ordered list of S3 keys as order.json to the bucket.
local function writeOrderJson(publishSettings, orderedKeys, collectionName, manifestKey, media)
  if not orderedKeys or #orderedKeys == 0 then return end
  if not manifestKey or manifestKey == '' then return end

  local prefix = orderedKeys[1]:match('^(.*/)') or ''

  local keyStrings, mediaStrings = {}, {}
  for _, k in ipairs(orderedKeys) do
    table.insert(keyStrings, jsonString(k))
    local m = media and media[k]
    if m and m.w and m.h then
      table.insert(mediaStrings, string.format('%s:{"w":%d,"h":%d}', jsonString(k), m.w, m.h))
    end
  end

  local json = string.format(
    '{"collection":%s,"prefix":%s,"photos":[%s]%s}',
    jsonString(collectionName or ''),
    jsonString(prefix),
    table.concat(keyStrings, ','),
    #mediaStrings > 0 and (',"media":{' .. table.concat(mediaStrings, ',') .. '}') or ''
  )

  local ok, err = S3Upload.putContent {
    content           = json,
    key               = manifestKey,
    endpoint          = publishSettings.endpoint,
    bucket            = publishSettings.bucket,
    region            = publishSettings.region or 'auto',
    accessKeyId       = publishSettings.accessKeyId,
    secretAccessKey   = publishSettings.secretAccessKey,
    signingHelperPath = signingHelperPath,
  }
  if not ok then
    LrDialogs.message('Light3: order.json failed', err or 'unknown error', 'critical')
  end
end

-- ---------------------------------------------------------------------------
-- Build and upload order.json — called directly from processRenderedPhotos.
-- Uses pubCollection:getPublishedPhotos() as the authoritative source of order
-- so partial re-publishes insert photos at the correct position rather than
-- appending them. Falls back to renderedKeys when no published photos exist
-- yet (first publish of a collection).
-- ---------------------------------------------------------------------------

updateOrderJson = function(publishSettings, manifestKey, collectionName, renderedKeys, keyRenames, uuidToNewKey, pubCollection, renderedMedia, previousManifestKey)
  local finalKeys = {}

  -- Sizes from the last manifest (following renamed keys), updated with the
  -- videos rendered in this session.
  local previous, readErr = loadMedia(publishSettings, manifestKey, previousManifestKey)
  if not previous then
    LrDialogs.message('Light3: order.json not updated', readErr, 'critical')
    return
  end
  local media = {}
  for key, m in pairs(previous) do
    media[keyRenames[key] or key] = m
  end
  for key, m in pairs(renderedMedia or {}) do
    media[key] = m
  end

  if pubCollection then
    -- Build uuid → current key: existing remote IDs, overridden by just-rendered keys.
    local keyByUuid = {}
    for _, pubPhoto in ipairs(pubCollection:getPublishedPhotos() or {}) do
      local remoteId = pubPhoto:getRemoteId()
      if remoteId and remoteId ~= '' then
        local photo = type(pubPhoto.getPhoto) == 'function' and pubPhoto:getPhoto()
        local uuid  = photo and photo:getRawMetadata('uuid')
        if uuid then keyByUuid[uuid] = remoteId end
      end
    end
    for uuid, key in pairs(uuidToNewKey) do
      keyByUuid[uuid] = key
    end

    -- getPhotos() / getPublishedPhotos() both return photos in added order, not the
    -- collection's display sort. Sort by capture time to match the CaptureTime sort
    -- setting. For custom-sorted collections imposeSortOrderOnPublishedCollection will
    -- run after this and overwrite with the correct custom order.
    local ordered = {}
    for _, photo in ipairs(pubCollection:getPhotos() or {}) do
      local uuid = photo:getRawMetadata('uuid')
      local key  = keyByUuid[uuid]
      if key and key ~= '' then
        table.insert(ordered, {
          key  = keyRenames[key] or key,
          time = photo:getRawMetadata('dateTimeOriginal') or 0,
        })
      end
    end
    table.sort(ordered, function(a, b) return a.time < b.time end)
    for _, item in ipairs(ordered) do
      table.insert(finalKeys, item.key)
    end
  end

  if #finalKeys == 0 then
    finalKeys = renderedKeys
  end

  writeOrderJson(publishSettings, finalKeys, collectionName, manifestKey, media)
end

-- ---------------------------------------------------------------------------
-- Impose sort order — called by Lightroom only for custom-sorted collections,
-- after processRenderedPhotos completes. Overwrites the capture-time-sorted
-- order.json produced by processRenderedPhotos with the user's custom order.
--
-- The SDK signature is (publishSettings, info, remoteIdSequence). The custom
-- order arrives in the THIRD argument: an array of the ids recorded via
-- rendition:recordPublishedPhotoId, which for Light3 are the S3 keys already
-- in the user's order. `info` carries collection identity (remoteCollectionId
-- and friends), not the photos — an earlier version read info.publishedPhotos,
-- which is always nil, so this callback returned without writing anything and
-- custom order never reached order.json.
-- ---------------------------------------------------------------------------

local function imposeSortOrderOnPublishedCollection(publishSettings, info, remoteIdSequence)
  if not remoteIdSequence or #remoteIdSequence == 0 then return end

  local finalKeys = {}
  for _, remoteId in ipairs(remoteIdSequence) do
    -- The SDK permits string or number ids; Light3 records S3 keys as strings.
    local key = tostring(remoteId or '')
    if key ~= '' then
      table.insert(finalKeys, key)
    end
  end
  if #finalKeys == 0 then return end

  -- Derive the path from the collection's live position in the hierarchy.
  -- info.parents holds collection sets only -- not the publish service -- so
  -- this produces the same shape as collectionPathFor does at publish time.
  --
  -- The remote id recorded at the last publish is only a fallback. Preferring
  -- it would ignore renames: recordRemoteCollectionId runs inside
  -- processRenderedPhotos, so a Publish Now after a rename renders nothing,
  -- re-records nothing, and would rewrite the manifest under the stale name.
  local collectionPath = collectionPathFromInfo(info)
  if collectionPath == '' then
    collectionPath = tostring((info and info.remoteCollectionId) or '')
  end

  local _, manifestKey = storageLayout(publishSettings, collectionPath)
  local collectionName = collectionPath:match('([^/]+)$') or ''

  local fallbackKey
  local recorded = tostring((info and info.remoteCollectionId) or '')
  if recorded ~= '' and recorded ~= collectionPath then
    local _, key = storageLayout(publishSettings, recorded)
    fallbackKey = key
  end
  local media, readErr = loadMedia(publishSettings, manifestKey, fallbackKey)
  if not media then
    LrDialogs.message('Light3: order.json not updated', readErr, 'critical')
    return
  end
  writeOrderJson(publishSettings, finalKeys, collectionName, manifestKey, media)
end

-- ---------------------------------------------------------------------------
-- Delete published photos
-- ---------------------------------------------------------------------------

local function deletePhotosFromPublishedCollection(publishSettings, arrayOfPhotoIds, deletedCallback, localCollectionId)
  -- The SDK passes the local collection id; it is the only way to find the
  -- manifest once image keys no longer encode which collection they belong to.
  local collectionPath = ''
  if localCollectionId then
    local ok, coll = pcall(function()
      return LrApplication.activeCatalog():getPublishedCollectionByLocalIdentifier(localCollectionId)
    end)
    if ok and coll then collectionPath = collectionPathFor(coll) end
  end
  local _, manifestKey = storageLayout(publishSettings, collectionPath)

  -- Build a set of deleted IDs for fast lookup
  local deleted = {}
  for _, photoId in ipairs(arrayOfPhotoIds) do
    if publishSettings.flatStorage then
      -- One object can back several collections, so removing a photo from a
      -- collection must not delete the shared object - it only drops out of
      -- this collection's manifest. Orphans are collected separately.
      deleted[photoId] = true
      if deletedCallback then deletedCallback(photoId) end
    else
      local ok, err = S3Upload.delete {
        key               = photoId,
        endpoint          = publishSettings.endpoint,
        bucket            = publishSettings.bucket,
        region            = publishSettings.region or 'auto',
        accessKeyId       = publishSettings.accessKeyId,
        secretAccessKey   = publishSettings.secretAccessKey,
        signingHelperPath = signingHelperPath,
      }
      if ok then
        deleted[photoId] = true
        if deletedCallback then deletedCallback(photoId) end
      else
        LrDialogs.message('Light3: delete failed', err or 'unknown error', 'critical')
      end
    end
  end

  -- If the collection could not be resolved, fall back to deriving the
  -- manifest location from a deleted key, which works in nested mode.
  if collectionPath == '' and not publishSettings.flatStorage then
    local sampleKey = arrayOfPhotoIds[1]
    if sampleKey then
      manifestKey = (sampleKey:match('^(.*/)') or '') .. 'order.json'
    end
  end

  -- Refresh the manifest by reading it back and filtering out deleted keys.
  if manifestKey and manifestKey ~= '' then
    local orderJson = S3Upload.getContent {
      key               = manifestKey,
      endpoint          = publishSettings.endpoint,
      bucket            = publishSettings.bucket,
      region            = publishSettings.region or 'auto',
      accessKeyId       = publishSettings.accessKeyId,
      secretAccessKey   = publishSettings.secretAccessKey,
      signingHelperPath = signingHelperPath,
    }

    if orderJson then
      local remainingKeys  = {}
      local collectionName = orderJson:match('"collection"%s*:%s*"([^"]+)"') or ''
      local photosJson     = orderJson:match('"photos"%s*:%s*%[(.-)%]')
      if photosJson then
        for key in photosJson:gmatch('"([^"]+)"') do
          if not deleted[key] then
            table.insert(remainingKeys, key)
          end
        end
      end
      writeOrderJson(publishSettings, remainingKeys, collectionName, manifestKey, parseMedia(orderJson))
    end
  end
end

-- ---------------------------------------------------------------------------
-- Publish service provider table
-- ---------------------------------------------------------------------------

return {

  supportsIncrementalPublish = 'only',
  supportsCustomSortOrder    = true,
  small_icon                 = 'light3_small.png',

  -- Metadata
  hideSections     = { 'exportLocation', 'fileNaming' },
  allowFileFormats = { 'JPEG', 'TIFF', 'PNG', 'DNG' },
  allowColorSpaces = nil,  -- all allowed
  canExportVideo   = true,

  -- Settings UI
  sectionsForTopOfDialog = sectionsForTopOfDialog,

  -- Defaults
  exportPresetFields = {
    { key = 'endpoint',           default = '' },
    { key = 'bucket',             default = '' },
    { key = 'region',             default = 'auto' },
    { key = 'accessKeyId',        default = '' },
    { key = 'secretAccessKey',    default = '' },
    { key = 'keyPrefix',          default = '' },
    { key = 'fileNamingTemplate', default = '<file>' },
    { key = 'flatStorage',        default = false },
    { key = 'manifestPrefix',     default = 'manifests/' },
    { key = 'compressVideos',     default = false },
    { key = 'videoPreset',        default = VideoTools.DEFAULT_PRESET },
  },

  -- Core publish callbacks
  processRenderedPhotos                    = processRenderedPhotos,
  deletePhotosFromPublishedCollection      = deletePhotosFromPublishedCollection,
  imposeSortOrderOnPublishedCollection     = imposeSortOrderOnPublishedCollection,

  -- Called when a collection or collection set is renamed. Under flat storage
  -- the images are prefix-independent, so only the manifest has to move, and
  -- it can move immediately rather than waiting for the next publish.
  --
  -- Deliberately does nothing in nested mode: there the images live under the
  -- collection's own prefix, so a rename would mean copying every object and
  -- rewriting Lightroom's record of each published photo.
  renamePublishedCollection = function(publishSettings, info)
    if not publishSettings.flatStorage then return end

    local collection = info and info.publishedCollection
    if not collection or type(collection.getName) ~= 'function' then return end

    local newPath = collectionPathFor(collection)
    local oldPath = tostring((info and info.remoteId) or '')
    if newPath == '' or oldPath == '' or newPath == oldPath then return end

    local _, oldKey = storageLayout(publishSettings, oldPath)
    local _, newKey = storageLayout(publishSettings, newPath)
    if oldKey == newKey then return end

    local args = {
      endpoint          = publishSettings.endpoint,
      bucket            = publishSettings.bucket,
      region            = publishSettings.region or 'auto',
      accessKeyId       = publishSettings.accessKeyId,
      secretAccessKey   = publishSettings.secretAccessKey,
      signingHelperPath = signingHelperPath,
    }

    local get = {}; for k, v in pairs(args) do get[k] = v end
    get.key = oldKey
    local manifest = S3Upload.getContent(get)
    if not manifest then return end   -- nothing published under the old name yet

    -- Keep the collection field in step with the key it now lives under.
    local newName = newPath:match('([^/]+)$') or ''
    manifest = manifest:gsub('"collection"%s*:%s*"[^"]*"',
                             '"collection":"' .. newName .. '"', 1)

    local put = {}; for k, v in pairs(args) do put[k] = v end
    put.key = newKey; put.content = manifest
    local ok, err = S3Upload.putContent(put)
    if not ok then
      LrDialogs.message('Light3: could not move the manifest',
                        err or 'unknown error', 'critical')
      return
    end

    local del = {}; for k, v in pairs(args) do del[k] = v end
    del.key = oldKey
    S3Upload.delete(del)
  end,

}
