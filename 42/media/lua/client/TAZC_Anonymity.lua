--[[
================================================================================
    Terror AustraliZ Chat: Anonymity System
    
    Determines whether a speaker should be anonymous based on distance and
    face-covering clothing. Supports roleplay scenarios where players may
    not recognize distant speakers or masked individuals.
    
    RULES:
    - Within recognition range + unmasked -> Real name
    - Within recognition range + masked -> "A Masked Figure"
    - Beyond recognition range -> "Someone"
    - Mask state never once resolved for this player (e.g. they just
      logged in or just came into view, clothing hasn't synced yet) ->
      "Someone", same as beyond-range. Self-heals to the real state
      (name or masked) the instant real worn-item data lands. NOT shown
      for an ordinary mid-play hiccup once a player has resolved before;
      see getMaskState's doc comment for that distinction.
    - Radio, masked speaker -> "A Masked Figure" (mask honoured, same as
      proximity chat; distance is ignored on radio)
    - Radio, unmasked + resolvable -> Real name
    - Radio, speaker unresolvable (cross-cell, no local player object at
      all, OR mask state never once resolved) -> "A Masculine Voice"/
      "A Feminine Voice" from the server-computed gender flag, or "A Voice
      on the Radio" if even that didn't arrive

    Author: Kialae (Mongoose Server)
    License: MIT
================================================================================
]]

local TAZC_Core = require("TAZC_Core")
local TAZC_Config = require("TAZC_Config")

local dbg = TAZC_Core.debugger("ANON")

local TAZC_Anonymity = {}

-- ============================================================================
-- CONFIGURATION
-- ============================================================================

TAZC_Anonymity.Config = {
    -- Distance in tiles within which players can recognize each other.
    -- This is a fallback; actual runtime value is read from TAZC_Config.Ranges.say
    -- (see getDisplayName). Anonymity tracks SayRange on the principle that if
    -- you can hear someone, you can recognize them.
    recognitionRange = 15,
    
    -- Display names for anonymous speakers
    distantName = "Someone",
    maskedName = "A Masked Figure",

    -- Radio speaker whose player object isn't available client-side
    -- (different cell, disconnected mid-broadcast). We can't resolve them
    -- to a local player object at all, but the server still tells us their
    -- gender (msgData.senderIsFemale, computed authoritatively server-side
    -- (see TAZC_Server.routeRadio), so the line identifies a voice
    -- instead of a name. radioName is the last-resort fallback for the
    -- rare case even that flag didn't arrive.
    voiceMasculine = "A Masculine Voice",
    voiceFeminine = "A Feminine Voice",
    radioName = "A Voice on the Radio",

    -- Chat-panel name color for anonymous speakers. Overrides the speaker's
    -- signature color; regulars can read a color at a glance, which would
    -- un-mask the mask.
    anonymousColor = {180, 180, 180},
    
    -- Body locations that hide identity (mouth/full face coverage).
    --
    -- B42 fix (0.8.16.6): wornItem:getLocation() returns a real
    -- zombie.scripting.objects.ItemBodyLocation object (confirmed
    -- @UsedFromLua and extracted from the shipped jar, the same method the
    -- Deaf-trait fix used), and vanilla lua NEVER compares it to a string; it
    -- always compares by `==` against the ItemBodyLocation global's own
    -- fields (e.g. ISInventoryPaneContextMenu.lua:
    -- `wornItem:getLocation() == ItemBodyLocation.SWEATER_HAT`). These
    -- names are field names on that global, resolved at check time,
    -- NOT the lowercase "base:mask"/"base:fullhat" strings from clothing
    -- item scripts' own BodyLocation= key (that key only exists at the
    -- item-script level; the runtime object never stringifies back to it).
    identityHidingSlots = {
        "MASK",       -- Bandanas, surgical masks, shemagh (face mode)
        "FULL_HAT",   -- Balaclavas, full-face helmets, NBC masks
    },
    
    -- Specific items that hide identity even if not in standard slots
    -- Use full item type e.g. "Base.Hat_GasMask"
    alsoHidesIdentity = {
        "Base.Hat_GasMask",
    },
    
    -- Items that should NOT hide identity despite being in identity-hiding slots
    -- (empty by default, but available for server customization)
    neverHidesIdentity = {
        -- "Base.Hat_SurgicalMask_Blue",  -- Example: medical masks don't hide identity
    },
}

-- ============================================================================
-- MASK CACHE
-- Using OnClothingUpdated event for efficient mask detection per Gem's research.
-- Polling getWornItems() every frame is expensive; cache invalidates on change.
-- ============================================================================

-- Cache: key = player OnlineID, value = { isMasked = bool, timestamp = number }
TAZC_Anonymity.MaskCache = {}

-- Cache expiry in milliseconds (fallback if event doesn't fire)
TAZC_Anonymity.CACHE_EXPIRY_MS = 5000

--[[
    Update mask cache for a player. Called from OnClothingUpdated hook.
    @param player IsoGameCharacter
]]
function TAZC_Anonymity.updateMaskCache(player)
    if not player then return end
    
    local ok, onlineID = pcall(function() return player:getOnlineID() end)
    if not ok or not onlineID then return end
    
    -- Force a fresh mask check
    local isMasked, isReliable = TAZC_Anonymity.checkMaskDirect(player)
    
    -- Only cache if reliable (clothing event should always have data, but be safe)
    if isReliable then
        TAZC_Anonymity.MaskCache[onlineID] = {
            isMasked = isMasked,
            timestamp = getTimestampMs()
        }
        dbg("updateMaskCache: player %s (ID=%d) -> masked=%s", 
            tostring(player:getUsername()), onlineID, tostring(isMasked))
    else
        dbg("updateMaskCache: player %s (ID=%d) -> unreliable, not caching", 
            tostring(player:getUsername()), onlineID)
    end
end

--[[
    Get cached mask status, or check directly if cache miss/stale.
    Only caches reliable results; if clothing data hasn't synced yet, keeps re-checking.
    @param player IsoPlayer
    @return boolean
]]
function TAZC_Anonymity.isMasked(player)
    if not player then return false end
    
    local ok, onlineID = pcall(function() return player:getOnlineID() end)
    if not ok or not onlineID then 
        -- Can't get ID, fall back to direct check (don't cache)
        local isMasked, _ = TAZC_Anonymity.checkMaskDirect(player)
        return isMasked
    end
    
    local cached = TAZC_Anonymity.MaskCache[onlineID]
    local now = getTimestampMs()
    
    -- Use cache if fresh
    if cached and (now - cached.timestamp) < TAZC_Anonymity.CACHE_EXPIRY_MS then
        dbg("isMasked: using cached value for ID=%d -> %s", onlineID, tostring(cached.isMasked))
        return cached.isMasked
    end
    
    -- Cache miss or stale, check directly
    local isMasked, isReliable = TAZC_Anonymity.checkMaskDirect(player)
    
    -- Only cache if the result is reliable (we had actual clothing data)
    if isReliable then
        TAZC_Anonymity.MaskCache[onlineID] = {
            isMasked = isMasked,
            timestamp = now
        }
        dbg("isMasked: cached reliable result for ID=%d -> %s", onlineID, tostring(isMasked))
    else
        dbg("isMasked: unreliable result for ID=%d (data not synced?), not caching", onlineID)
    end
    
    return isMasked
end

-- ============================================================================
-- HELPER FUNCTIONS
-- ============================================================================

-- Calculate distance between two players in tiles
local function getDistanceBetween(player1, player2)
    if not player1 or not player2 then return 999 end
    
    local ok, distance = pcall(function()
        local x1, y1 = player1:getX(), player1:getY()
        local x2, y2 = player2:getX(), player2:getY()
        return TAZC_Core.distance2D(x1, y1, x2, y2)
    end)
    
    if not ok then return 999 end
    return distance
end

-- Check if item type is in the exception list
local function isInList(itemType, list)
    for _, entry in ipairs(list) do
        if entry == itemType then
            return true
        end
    end
    return false
end

-- ============================================================================
-- MASK DETECTION
-- ============================================================================

-- Read the appearance B42 actually replicates and renders for remote
-- players. Unlike getWornItems(), this collection stays authoritative on
-- multiplayer clients in 42.20; it's what let a bare-faced remote player
-- (WornItems still empty because clothing hadn't synced yet) be told apart
-- from a genuinely masked one, which the old single-path WornItems scan
-- below could never distinguish and is the real fix for the 2026-08-15
-- fail-open workaround documented on checkMaskDirect.
--
-- VERIFICATION NOTE: ItemVisuals/ItemTag.IS_DISGUISE/IS_LOWER_DISGUISE/
-- IS_UPPER_DISGUISE are ported from upstream MongooseChat and NOT
-- independently re-verified against this project's shipped jar (no
-- jar/javap decompiling tooling was available in this environment to
-- cross-check them the way CharacterTrait.DEAF was). Every field is
-- existence-checked before use and the whole thing is pcall-guarded, so a
-- wrong assumption here degrades to "unreliable" and falls through to
-- checkNativeDisguise, then the WornItems fallback. It cannot make mask
-- detection less safe than before, only less effective if these specific
-- fields turn out not to exist. Confirm live before fully trusting it.
local function checkReplicatedDisguise(player)
    local ok, result, reliable, reason = pcall(function()
        if not ItemVisuals then
            return nil, false, "item_visuals_class_unavailable"
        end
        if not ItemTag
           or not ItemTag.IS_DISGUISE
           or not ItemTag.IS_LOWER_DISGUISE
           or not ItemTag.IS_UPPER_DISGUISE then
            return nil, false, "disguise_tags_unavailable"
        end
        if not ItemBodyLocation or not ItemBodyLocation.MASK then
            return nil, false, "mask_location_unavailable"
        end

        local visuals = ItemVisuals.new()
        if not visuals then
            return nil, false, "item_visuals_create_failed"
        end
        player:getItemVisuals(visuals)

        local size = visuals:size()
        if type(size) ~= "number" or size < 0 or size ~= math.floor(size) then
            return nil, false, "item_visuals_size_unavailable"
        end

        local hasLowerDisguise = false
        local hasUpperDisguise = false

        for i = 0, size - 1 do
            local visual = visuals:get(i)
            if visual then
                -- Vanilla's own calculation ignores visuals whose script item
                -- cannot be resolved (e.g. while a removed mod item is being
                -- discarded), so mirror that behaviour here.
                local scriptItem = visual:getScriptItem()
                if scriptItem then
                    local itemType = nil
                    local typeOk, fullName = pcall(function() return scriptItem:getFullName() end)
                    if typeOk and type(fullName) == "string" and fullName ~= "" then
                        itemType = fullName
                    else
                        local visualTypeOk, visualType = pcall(function() return visual:getItemType() end)
                        if visualTypeOk and type(visualType) == "string" and visualType ~= "" then
                            itemType = visualType
                        end
                    end

                    local excluded = itemType
                        and isInList(itemType, TAZC_Anonymity.Config.neverHidesIdentity)
                    if not excluded then
                        local location = scriptItem:getBodyLocation()
                        if location == ItemBodyLocation.MASK then
                            return true, true
                        end
                        if itemType
                           and isInList(itemType, TAZC_Anonymity.Config.alsoHidesIdentity) then
                            return true, true
                        end
                        if scriptItem:hasTag(ItemTag.IS_DISGUISE) then
                            return true, true
                        end
                        if scriptItem:hasTag(ItemTag.IS_LOWER_DISGUISE) then
                            hasLowerDisguise = true
                        end
                        if scriptItem:hasTag(ItemTag.IS_UPPER_DISGUISE) then
                            hasUpperDisguise = true
                        end
                    end
                end
            end
        end

        return hasLowerDisguise and hasUpperDisguise, true
    end)

    if not ok then
        return nil, false, "item_visuals_read_failed"
    end
    return result, reliable, reason
end

-- 42.20 exposes this public boolean directly to Lua per upstream, a cheap,
-- reliable fallback if replicated ItemVisuals can't be inspected. Same
-- verification caveat as checkReplicatedDisguise above: not independently
-- confirmed against this project's jar, pcall-guarded so an unavailable/
-- wrong-shaped method just falls through to the WornItems compatibility path.
local function checkNativeDisguise(player)
    local ok, result = pcall(function() return player:isDisguised() end)
    if ok and type(result) == "boolean" then
        return result, true
    end
    return nil, false
end

--[[
    Direct check if a player is wearing something that hides their identity.
    Called by the caching wrapper isMasked(); do not call directly.

    Priority order: replicated ItemVisuals (checkReplicatedDisguise, the
    appearance actually rendered for remote players) first, then the native
    isDisguised boolean (checkNativeDisguise), then the historical WornItems
    scan below purely as a last-resort compatibility fallback if neither
    modern API is available/reliable. The WornItems scan's own fail-open
    design (see its "Design decision" note below) stays exactly as it was;
    it's now just a fallback tier instead of the only signal, since the two
    checks above resolve most reads with real data instead of a guess.

    B42: iterates WornItems by index (avoids the unstable BodyLocations
    global); each entry's getLocation() gives the slot, getItem() the item.

    0.8.16.6 fix, root cause (cobra report: players showed as masked while
    wearing nothing): getLocation() returns a real
    zombie.scripting.objects.ItemBodyLocation object, not a string (verified
    against the shipped jar and vanilla lua's own usage, same extraction
    method as the Deaf-trait fix). The old code stringified it
    (tostring(bodyLocation)) and compared against the lowercase
    "base:mask"/"base:fullhat" script keys; that comparison could never
    genuinely match (those keys only exist in the item SCRIPT definition,
    not the runtime object), and calling tostring() on the raw object was
    never proven safe on real Kahlua. tostring() ran unguarded (only
    getLocation()/getItem() themselves were individually pcall-wrapped),
    so any failure there escaped the per-item loop and tripped this
    function's OUTER pcall below, which used to fail CLOSED (masked) for
    ANY player wearing ANY clothing at all, i.e. everyone. Fixed by
    comparing bodyLocation directly (`==`, object identity) against the
    real ItemBodyLocation global's own fields, the exact idiom vanilla lua
    uses everywhere (e.g. ISInventoryPaneContextMenu.lua:
    wornItem:getLocation() == ItemBodyLocation.SWEATER_HAT), with no
    stringification anywhere in the hot path.

    Design decision (changed 2026-08-15): the original fail-closed design
    here made ordinary clothing-sync hiccups read as "masked", surfacing
    often enough in play (isMasked is polled every frame from TAZC_Bio's
    nameplate loop) that standing right next to an unmasked player could
    still show no name until the read happened to resolve. That's a worse
    everyday experience than the brief leak it guarded against, so an
    unverifiable read (nil container, unsynced size=0, an errored Java
    call) now fails OPEN (reports NOT masked) rather than hiding a name
    on a guess. A player is only ever reported masked once real worn-item
    data actually says so. A read stays uncached (reliable=false) whenever
    it's not backed by genuine data, so a following call keeps re-checking
    and self-heals to the true state the moment real data lands, the same
    self-healing as before, just inverted which state it guesses meanwhile.

    @param player IsoPlayer to check
    @return boolean true if identity is hidden, false if not (or unverifiable)
    @return boolean true if the read was reliable (false = fail-open guess, don't cache)
]]
function TAZC_Anonymity.checkMaskDirect(player)
    if not player then return false, false end  -- No player: can't verify, fail open

    local visualResult, visualReliable = checkReplicatedDisguise(player)
    if visualReliable == true and type(visualResult) == "boolean" then
        dbg("checkMaskDirect: replicated appearance for %s -> masked=%s",
            tostring(player:getUsername() or "?"), tostring(visualResult))
        return visualResult, true
    end

    local nativeResult, nativeReliable = checkNativeDisguise(player)
    if nativeReliable == true and type(nativeResult) == "boolean" then
        dbg("checkMaskDirect: native disguise state for %s -> masked=%s",
            tostring(player:getUsername() or "?"), tostring(nativeResult))
        return nativeResult, true
    end

    dbg("checkMaskDirect: modern appearance APIs unavailable for %s; using legacy WornItems",
        tostring(player:getUsername() or "?"))

    -- Wrap all Java calls in pcall for safety
    local ok, result, reliable = pcall(function()
        -- Get worn items container; this is always available on a valid player
        local wornItems = player:getWornItems()
        dbg("checkMaskDirect: wornItems=%s (type=%s) for %s",
            tostring(wornItems), type(wornItems), tostring(player:getUsername() or "?"))
        if not wornItems then return false, false end  -- Can't get data: fail open

        -- Resolve the configured slot NAMES (see Config.identityHidingSlots)
        -- against the real ItemBodyLocation global's own fields; a name
        -- with no matching field (typo, or the global itself unavailable)
        -- is skipped rather than erroring.
        local hidingSlots = {}
        if ItemBodyLocation then
            for _, slotName in ipairs(TAZC_Anonymity.Config.identityHidingSlots) do
                local slotObj = ItemBodyLocation[slotName]
                if slotObj then
                    hidingSlots[slotObj] = true
                end
            end
        end

        local size = wornItems:size()
        dbg("checkMaskDirect: checking %d worn items for player %s", size,
            tostring(player:getUsername() or "?"))

        -- B42: remote players may report size=0 before clothing has synced --
        -- unverifiable, so fail open (not masked) instead of hiding a name
        -- over a sync gap; re-checked every call (reliable=false) until
        -- real data lands.
        if size == 0 then
            dbg("checkMaskDirect: wornItems empty for %s -> unreliable, not masking until synced",
                tostring(player:getUsername() or "?"))
            return false, false
        end

        for i = 0, size - 1 do
            local wornItem = wornItems:get(i)  -- B42: Returns WornItem wrapper, not InventoryItem
            if wornItem then
                -- WornItem is a tuple: getLocation() for slot, getItem() for the actual item
                local locOk, bodyLocation = pcall(function() return wornItem:getLocation() end)
                local itemOk, actualItem = pcall(function() return wornItem:getItem() end)

                bodyLocation = locOk and bodyLocation or nil

                -- Get item type from the inner InventoryItem
                local itemType = nil
                if itemOk and actualItem then
                    local typeOk, iType = pcall(function() return actualItem:getFullType() end)
                    itemType = typeOk and iType or nil
                end

                dbg("  [%d] %s @ slot present=%s", i, tostring(itemType or "nil"), tostring(bodyLocation ~= nil))

                -- Check 1: Is item in an identity-hiding slot? Object-identity
                -- compare against the real ItemBodyLocation field (see the
                -- function doc above) -- never stringified.
                local slotMatch = bodyLocation and hidingSlots[bodyLocation]
                if slotMatch then
                    -- Check if this specific item is exempt
                    if not isInList(itemType, TAZC_Anonymity.Config.neverHidesIdentity) then
                        dbg("checkMaskDirect: player %s has %s in a hiding slot -> MASKED",
                            tostring(player:getUsername()), tostring(itemType))
                        return true, true  -- Masked, reliable
                    end
                end

                -- Check 2: Is item in the alsoHidesIdentity exception list?
                if isInList(itemType, TAZC_Anonymity.Config.alsoHidesIdentity) then
                    dbg("checkMaskDirect: player %s has exception item %s -> MASKED",
                        tostring(player:getUsername()), tostring(itemType))
                    return true, true  -- Masked, reliable
                end
            end
        end

        dbg("checkMaskDirect: player %s has no identity-hiding items -> NOT MASKED",
            tostring(player:getUsername() or "?"))
        return false, true  -- Not masked, reliable (we had data to check)
    end)

    if not ok then
        dbg("checkMaskDirect: error checking player, failing OPEN (not masked, uncached): %s", tostring(result))
        return false, false  -- Errored check: fail open (don't hide a name on a guess)
    end

    return result, reliable
end

--[[
    Tri-state mask resolution for a REMOTE player: "masked", "unmasked", or
    "unknown". This is what tells apart two different kinds of unreliable
    read that a plain boolean can't distinguish:
      - Never once resolved for this player (e.g. they just logged in or
        just came into view and clothing hasn't synced yet) -> "unknown".
        Caller should show something neutral (getDisplayName renders
        Config.distantName, "Someone"), not a guessed real name, and not
        a guessed mask either.
      - Was resolved before (a cache entry exists), this read just hiccuped
        or the 5s cache expired -> keep reporting that last known state.
        This is what stops an ordinary mid-play hiccup from flickering to
        "Someone" or flipping mask state every re-check; only a player
        who has NEVER once resolved falls through to genuinely "unknown".
    @param player IsoPlayer (remote) to check
    @return string "masked" | "unmasked" | "unknown"
]]
function TAZC_Anonymity.getMaskState(player)
    if not player then return "unknown" end

    local ok, onlineID = pcall(function() return player:getOnlineID() end)
    if not ok or not onlineID then
        local isMasked, isReliable = TAZC_Anonymity.checkMaskDirect(player)
        if not isReliable then return "unknown" end
        return isMasked and "masked" or "unmasked"
    end

    local cached = TAZC_Anonymity.MaskCache[onlineID]
    local now = getTimestampMs()

    if cached and (now - cached.timestamp) < TAZC_Anonymity.CACHE_EXPIRY_MS then
        return cached.isMasked and "masked" or "unmasked"
    end

    local isMasked, isReliable = TAZC_Anonymity.checkMaskDirect(player)

    if isReliable then
        TAZC_Anonymity.MaskCache[onlineID] = { isMasked = isMasked, timestamp = now }
        return isMasked and "masked" or "unmasked"
    end

    if cached then
        return cached.isMasked and "masked" or "unmasked"
    end

    return "unknown"
end

-- ============================================================================
-- MAIN API
-- ============================================================================

--[[
    Get the display name for a speaker from the local player's perspective.
    
    @param speakerPlayer IsoPlayer who is speaking (can be nil if not found)
    @param speakerUsername string username of the speaker
    @param realCharacterName string the speaker's actual character name
    @return string the name to display
    @return boolean true if the speaker is anonymous
    @return boolean true if the speaker is distant (beyond recognition range)
]]
function TAZC_Anonymity.getDisplayName(speakerPlayer, speakerUsername, realCharacterName)
    local localPlayer = getPlayer()
    if not localPlayer then
        return realCharacterName, false, false
    end
    
    -- Check if anonymity system is enabled in sandbox settings
    if TAZC_Config.liveSandbox("AnonymityEnabled", true) == false then
        return realCharacterName, false, false
    end
    
    -- Speaking about yourself?
    local ok, localUsername = pcall(function() return localPlayer:getUsername() end)
    localUsername = ok and localUsername or ""
    if speakerUsername == localUsername then
        -- Self-indicator: if local player is masked, show them as masked to themselves
        -- This lets players know their disguise is working in chat too
        if TAZC_Anonymity.isMasked(localPlayer) then
            return TAZC_Anonymity.Config.maskedName, true, false  -- name, isAnonymous, isDistant
        end
        return realCharacterName, false, false
    end
    
    -- Can't find the speaker player object. No mask or distance to check
    -- against. Investigated (wave-3): getDisplayName's other two callers
    -- (TAZC_Bio's nameplate loop, TAZC_CharacterSheet.open) both guard for and
    -- only ever pass an already-resolved player object, never nil; this
    -- branch exists solely for TAZC_Client.onChatMessage's
    -- getPlayerByUsername(msgData.username) lookup, which CAN be nil for a
    -- genuine remote speaker (within the server's own say/yell range, just
    -- not yet streamed to this client). That is an unverified remote
    -- identity, so fail closed here exactly like routeVanillaChatLine's own
    -- unresolvable-speaker branch does, instead of trusting the raw name.
    if not speakerPlayer then
        dbg("getDisplayName: no player object for %s, failing closed to masked", speakerUsername)
        return TAZC_Anonymity.Config.maskedName, true, false
    end
    
    -- Check if player is visible (game's native visibility system)
    -- B42: Use checkCanSeeClient() which handles depth buffer, vision cones, 
    -- ghost mode, and faction visibility. IsVisibleToPlayer is deprecated.
    local visOk, canSee = pcall(function() 
        return localPlayer:checkCanSeeClient(speakerPlayer)
    end)
    dbg("getDisplayName: %s visibility check: visOk=%s, canSee=%s (type=%s)",
        speakerUsername, tostring(visOk), tostring(canSee), type(canSee))
    -- Not visible, OR the visibility check itself errored: either way we
    -- can't confirm the speaker is recognizable, so both resolve anonymous.
    -- An errored read fails closed here exactly like checkMaskDirect's own
    -- errored Java calls do, rather than falling through to the distance/
    -- mask checks below on a visibility state we never actually verified.
    if not visOk or canSee == false then
        dbg("getDisplayName: %s is not visible to local player -> '%s'", 
            speakerUsername, TAZC_Anonymity.Config.distantName)
        return TAZC_Anonymity.Config.distantName, true, true
    end
    
    -- Check z-level (different floors = can't recognize)
    local zOk1, localZ = pcall(function() return localPlayer:getZ() end)
    local zOk2, speakerZ = pcall(function() return speakerPlayer:getZ() end)
    localZ = zOk1 and localZ or 0
    speakerZ = zOk2 and speakerZ or 0
    if math.floor(localZ) ~= math.floor(speakerZ) then
        dbg("getDisplayName: %s is on different floor (z=%d vs %d) -> '%s'", 
            speakerUsername, math.floor(speakerZ), math.floor(localZ), TAZC_Anonymity.Config.distantName)
        return TAZC_Anonymity.Config.distantName, true, true
    end
    
    -- Calculate distance
    local distance = getDistanceBetween(localPlayer, speakerPlayer)

    -- Recognition range tracks SayRange. If you can hear someone, you can
    -- recognize them. Falls back to the fixed 15-tile default if TAZC_Config
    -- hasn't been populated yet (pre-sandbox-sync).
    local recognitionRange = TAZC_Config.Ranges.say or TAZC_Anonymity.Config.recognitionRange
    local inRange = distance <= recognitionRange
    
    dbg("getDisplayName: %s at distance %.1f (range=%d, inRange=%s)",
        speakerUsername, distance, recognitionRange, tostring(inRange))
    
    -- Beyond recognition range = "Someone"
    if not inRange then
        dbg("getDisplayName: %s is distant -> '%s'", 
            speakerUsername, TAZC_Anonymity.Config.distantName)
        return TAZC_Anonymity.Config.distantName, true, true  -- name, isAnonymous, isDistant
    end
    
    -- Within range: resolve mask state. "unknown" (never synced, e.g.
    -- just logged in or just came into view) renders as distantName
    -- ("Someone"), distinct from both a real name and a genuine mask, and
    -- self-heals to the real state the moment clothing data lands; see
    -- getMaskState's doc comment for why this doesn't flicker mid-play.
    local maskState = TAZC_Anonymity.getMaskState(speakerPlayer)

    if maskState == "masked" then
        dbg("getDisplayName: %s is masked -> '%s'",
            speakerUsername, TAZC_Anonymity.Config.maskedName)
        return TAZC_Anonymity.Config.maskedName, true, false  -- name, isAnonymous, isDistant
    end

    if maskState == "unknown" then
        dbg("getDisplayName: %s mask state unresolved (not synced yet) -> '%s'",
            speakerUsername, TAZC_Anonymity.Config.distantName)
        return TAZC_Anonymity.Config.distantName, true, true  -- name, isAnonymous, isDistant
    end

    -- Within range and unmasked = real name
    dbg("getDisplayName: %s is recognizable -> '%s'",
        speakerUsername, realCharacterName)
    return realCharacterName, false, false  -- name, isAnonymous, isDistant
end

-- ============================================================================
-- SIGHT (R-A2/R-A3/R-A6/R-A9): signed-modality display gate plus the Deaf
-- reception ladder. Reuses the exact LOS + z-level primitive getDisplayName
-- already runs (checkCanSeeClient + the z-floor compare), pulled out here
-- so a caller that needs a plain "can I see them" boolean, not a full
-- name resolution, doesn't re-derive the pcall/fail-closed dance.
--
-- TRUST NOTE (R-A3): this is a CLIENT-side read, the only place the
-- checkCanSeeClient primitive exists, the exact same documented tamper
-- class as every mask/distance check elsewhere in this module. A modified
-- client could lie about what it can see. Server-side range gating
-- (routeProximity's existing channel ranges) is the only enforcement that
-- can't be spoofed; sight is a display-layer refinement on top of it, not
-- a security boundary.
-- ============================================================================

--[[
    Can the local player currently see `otherPlayer`? Fails CLOSED (false)
    on no local player, no otherPlayer, an errored Java call, or a
    different floor. "Cannot verify" always means "not shown", never
    "shown by default."
    @return boolean
]]
function TAZC_Anonymity.canSee(otherPlayer)
    if not otherPlayer then return false end
    local localPlayer = getPlayer()
    if not localPlayer then return false end

    -- M5 fix: self-exemption, same precedent as getDisplayName's own
    -- explicit self-case above ("Speaking about yourself?"); a signer
    -- must always see their own signs. checkCanSeeClient is built to
    -- answer "can I see THAT OTHER player"; whether it behaves sanely when
    -- asked about yourself is untested (LIVE-VERIFICATION-NEEDED on
    -- cobra). Comparing usernames sidesteps the question rather than
    -- trusting an edge case of a primitive built for someone else. An
    -- errored username read falls through to the normal check below.
    local selfOk, isSelf = pcall(function()
        return otherPlayer:getUsername() == localPlayer:getUsername()
    end)
    if selfOk and isSelf then return true end

    local visOk, canSee = pcall(function()
        return localPlayer:checkCanSeeClient(otherPlayer)
    end)
    if not visOk or canSee ~= true then return false end

    local zOk1, localZ = pcall(function() return localPlayer:getZ() end)
    local zOk2, otherZ = pcall(function() return otherPlayer:getZ() end)
    if not zOk1 or not zOk2 then return false end
    return math.floor(localZ) == math.floor(otherZ)
end

-- Point-blank range: ASL is always legible here regardless of what
-- checkCanSeeClient reports. Added because checkCanSeeClient conflates true
-- geometric occlusion with facing-direction/vision-cone/depth-buffer quirks
-- into one boolean with no way to tell them apart, and that ambiguity was
-- silently swallowing nearly all signed comprehension (players could
-- produce full ASL sentences but almost never understand one signed back).
-- At 6 tiles a signer is conversationally close enough that "the game
-- thinks you can't see them" is overwhelmingly a facing/cone false
-- negative, not a real wall, so it's safe to bypass canSee() entirely.
local SIGNED_ALWAYS_VISIBLE_DISTANCE = 6
-- Beyond canSee() range (or on an uncertain canSee() failure) but still
-- plausibly in the scene: downgrade to "presence" instead of "nothing".
local SIGNED_PRESENCE_DISTANCE = 15

--[[
    How should the local player perceive a SIGNED message from
    `speakerPlayer`? Returns { mode = "full"|"presence"|"nothing" }:
      "full"     : within point-blank range, OR canSee() confirms sight.
                    Normal signed-language rendering applies.
      "presence" : beyond canSee() range (or canSee() came back false) but
                    still within SIGNED_PRESENCE_DISTANCE. Caller should
                    show a vague "hands are moving" placeholder, not the
                    actual signed content.
      "nothing"  : different floor, or beyond SIGNED_PRESENCE_DISTANCE, or
                    any error. Fails CLOSED, same posture as canSee.
    Unlike deafReception, this does NOT fail open: suppressing a signed
    message a player couldn't plausibly have seen is the safe direction,
    exactly like canSee's own fail-closed posture.
    @return table { mode = string }
]]
function TAZC_Anonymity.signedReception(speakerPlayer)
    local ok, result = pcall(function()
        if not speakerPlayer then return { mode = "nothing" } end
        local localPlayer = getPlayer()
        if not localPlayer then return { mode = "nothing" } end

        local zOk1, localZ = pcall(function() return localPlayer:getZ() end)
        local zOk2, speakerZ = pcall(function() return speakerPlayer:getZ() end)
        if not zOk1 or not zOk2 or math.floor(localZ) ~= math.floor(speakerZ) then
            return { mode = "nothing" }
        end

        local distance = getDistanceBetween(localPlayer, speakerPlayer)

        if distance <= SIGNED_ALWAYS_VISIBLE_DISTANCE then
            return { mode = "full" }
        end

        if TAZC_Anonymity.canSee(speakerPlayer) then
            return { mode = "full" }
        end

        if distance <= SIGNED_PRESENCE_DISTANCE then
            return { mode = "presence" }
        end

        return { mode = "nothing" }
    end)
    if not ok then
        dbg("signedReception: errored, failing closed to 'nothing': %s", tostring(result))
        return { mode = "nothing" }
    end
    return result
end

--[[
    Is the LOCAL player Deaf (base:deaf trait, R-A6)? LIVE-VERIFIED
    (cobra incident, 0.8.16.6): the prior accessor --
    `player:getTraits():contains("Deaf")` -- crashed on real Kahlua
    (getTraits() is not a real instance method PZ exposes for a
    membership check; it doesn't appear anywhere in vanilla lua) and the
    resulting error escaped this function's own pcall, propagating all
    the way up through deafReception/onChatMessage to the visible client
    error every hearing player saw as a "..." bubble.

    The real, vanilla-proven idiom is `character:hasTrait(CharacterTrait.X)`
    -- used dozens of times across vanilla lua (ISBuildAction, ISHandcraft-
    Action, ISVehicleMenu, forageSystem, ISCraftAction, ...) with NO extra
    guarding, meaning the engine treats it as always-safe to call. Verified
    directly against the shipped projectzomboid.jar:
    zombie.scripting.objects.CharacterTrait carries a DEAF field whose
    string value is "Deaf" -- the exact same PascalCase pattern as
    HANDY -> "Handy". `CharacterTrait.DEAF` is used as the primary idiom;
    the raw string "Deaf" is a fallback only for the (should-never-happen)
    case where the CharacterTrait global itself isn't available.

    Fails to `false` (NOT Deaf) on ANY error: deliberately fail-open here,
    unlike the mask/radio checks elsewhere in this module. The asymmetry is
    intentional: an anonymity leak reveals a real player's identity, which
    is the more severe failure; a broken Deaf-trait read at worst means a
    hearing character occasionally reads a message a Deaf character
    shouldn't have (in-fiction: "lip-read unusually well that one time"),
    which is a minor, self-healing RP fudge, not a privacy problem. A broken
    read must never silently mute a hearing player's ordinary chat.
    @return boolean
]]
function TAZC_Anonymity.localPlayerIsDeaf()
    local ok, isDeaf = pcall(function()
        local p = getPlayer()
        if not p then return false end
        local traitType = (CharacterTrait and CharacterTrait.DEAF) or "Deaf"
        return p:hasTrait(traitType) == true
    end)
    if not ok then
        dbg("localPlayerIsDeaf: trait check errored, treating as NOT deaf (fail open): %s", tostring(isDeaf))
        return false
    end
    return isDeaf == true
end

--[[
    How should a Deaf local player perceive a SPOKEN message from
    `speakerPlayer`? Returns { mode = "full"|"nothing"|"presence"|"lipread" }:
      "full"     : not Deaf, or the sandbox has the trait's enforcement off.
                    Unaffected, normal spoken-language rendering applies.
      "nothing"  : Deaf and no sight of the speaker at all (no LOS, wrong
                    floor, through a wall). Speech through walls is nothing.
      "presence" : Deaf, sight confirmed, but beyond conversational range
                    (AddressedDistance). Real lipreading dies with distance.
      "lipread"  : Deaf, sight confirmed, within conversational range;
                    caller gaps the message (see shared/TAZC_Lipread.lua).
    Never "improvable to full": lipreading stays lossy at any distance
    inside range; this ladder has no state that climbs toward comprehension.

    OUTER SAFETY NET: the whole ladder runs inside its own pcall, and fails
    OPEN to "full", the same deliberate asymmetry as localPlayerIsDeaf above
    (see its doc comment): if ANY step here ever lets an error escape for a
    reason not yet seen, that error must still resolve to "full", never
    leave a hearing player's spoken message muffled or dropped because a
    Deaf-check hiccuped.
]]
function TAZC_Anonymity.deafReception(speakerPlayer)
    local ok, result = pcall(function()
        if TAZC_Config.liveSandbox("DeafTraitEnforced", true) == false then
            return { mode = "full" }
        end
        if not TAZC_Anonymity.localPlayerIsDeaf() then
            return { mode = "full" }
        end
        if not TAZC_Anonymity.canSee(speakerPlayer) then
            return { mode = "nothing" }
        end
        local localPlayer = getPlayer()
        local distance = getDistanceBetween(localPlayer, speakerPlayer)
        local addressedDistance = (TAZC_Config.Lang and TAZC_Config.Lang.addressedDistance) or 6
        if distance <= addressedDistance then
            return { mode = "lipread" }
        end
        return { mode = "presence" }
    end)
    if not ok then
        dbg("deafReception: errored, failing OPEN to 'full': %s", tostring(result))
        return { mode = "full" }
    end
    return result
end

--[[
    Convenience function to transform message data in place.
    Modifies msgData.characterName if the speaker should be anonymous.
    
    @param msgData table with username, characterName fields
    @param speakerPlayer IsoPlayer who is speaking (optional, will lookup if nil)
    @return boolean true if the name was anonymized
]]
function TAZC_Anonymity.anonymizeMessageData(msgData, speakerPlayer)
    if not msgData or not msgData.username then return false end
    
    local displayName, isAnonymous, isDistant = TAZC_Anonymity.getDisplayName(
        speakerPlayer,
        msgData.username,
        msgData.characterName or msgData.username
    )
    
    if isAnonymous then
        msgData.characterName = displayName
        msgData.isAnonymous = true
        msgData.isDistant = isDistant  -- true = hide avatar, false = masked but visible
        -- Neutralize the signature name color too (masked and distant alike):
        -- keeping it would let regulars identify masks at a glance.
        msgData.playerColor = TAZC_Anonymity.Config.anonymousColor
    end

    return isAnonymous
end

-- Renders msgData as an anonymous voice descriptor (gender-only, from the
-- server-computed senderIsFemale flag), for the two radio cases where the
-- speaker can't be safely identified at all: no local player object
-- (genuinely cross-cell), or mask state not yet resolved. Falls back to
-- the generic radioName if even senderIsFemale didn't arrive.
local function renderVoiceDescriptor(msgData, reasonForLog)
    local voiceName
    if msgData.senderIsFemale == true then
        voiceName = TAZC_Anonymity.Config.voiceFeminine
    elseif msgData.senderIsFemale == false then
        voiceName = TAZC_Anonymity.Config.voiceMasculine
    else
        voiceName = TAZC_Anonymity.Config.radioName
    end
    dbg("anonymizeRadioMessageData: %s %s -> '%s'",
        tostring(msgData.username), reasonForLog, voiceName)
    msgData.characterName = voiceName
    msgData.isAnonymous = true
    msgData.isDistant = true  -- nothing verified about them; hide avatar too
    msgData.playerColor = TAZC_Anonymity.Config.anonymousColor
    return true
end

--[[
    Radio variant of anonymizeMessageData.

    DESIGN DECISION (0.8.16.3): radio ignores DISTANCE but still honours the
    MASK. A voice on the radio is recognisable however far the speaker is, so
    the "Someone" (past recognition range) anonymisation does NOT apply;
    the real name the server sent is shown at any distance. But a MASK is a
    deliberate act of anonymity: someone roleplaying a hidden identity
    shouldn't be outed just because their hot mic reaches a listener past a
    wall or sightline. So a masked speaker still renders as "A Masked
    Figure" on the radio line, exactly as they do in proximity chat.

    The mask can only be checked when the speaker's player object is loaded
    on this client. A genuinely cross-cell speaker (no player object at all)
    can't have their mask checked OR their name safely shown. Unlike the
    old cross-cell handling, this no longer falls through to the real name.
    Instead it renders a voice descriptor: msgData.senderIsFemale is
    computed authoritatively SERVER-side (TAZC_Server.routeRadio has the
    real player object regardless of what's loaded on any given client) and
    carried on the wire specifically so this case can still say SOMETHING
    about the speaker without a local player object to check. Falls back to
    the generic radioName if even that flag didn't arrive.

    A speakerPlayer that exists but whose mask state is still "unknown"
    (clothing not synced yet, e.g. they just logged in) gets the same
    voice-descriptor treatment as the cross-cell case, for the same reason
    getDisplayName renders "Someone" rather than a guess: never show a real
    name OR a mask on an unresolved read.

    @param msgData table with username, characterName, senderIsFemale fields
    @param speakerPlayer IsoPlayer who is speaking (nil if not loaded here)
    @return boolean true if the name was anonymised
]]
function TAZC_Anonymity.anonymizeRadioMessageData(msgData, speakerPlayer)
    if not msgData or not msgData.username then return false end

    -- Anonymity disabled server-wide: real names everywhere, radio included.
    if TAZC_Config.liveSandbox("AnonymityEnabled", true) == false then
        return false
    end

    -- Cross-cell: no local player object, so the mask can't be checked at
    -- all.
    if not speakerPlayer then
        return renderVoiceDescriptor(msgData, "unresolved cross-cell")
    end

    local maskState = TAZC_Anonymity.getMaskState(speakerPlayer)

    -- Mask honoured, distance ignored. Same field contract as the proximity
    -- masked branch (name + neutral colour, avatar kept) so a masked radio
    -- line looks identical to a masked proximity line.
    if maskState == "masked" then
        dbg("anonymizeRadioMessageData: %s is masked -> '%s'",
            tostring(msgData.username), TAZC_Anonymity.Config.maskedName)
        msgData.characterName = TAZC_Anonymity.Config.maskedName
        msgData.isAnonymous = true
        msgData.isDistant = false  -- masked, but a real person, not a distant blur
        msgData.playerColor = TAZC_Anonymity.Config.anonymousColor
        return true
    end

    if maskState == "unknown" then
        return renderVoiceDescriptor(msgData, "mask state unresolved (not synced yet)")
    end

    -- Resolvable and unmasked: show the real name the server put in
    -- msgData.characterName.
    return false
end

-- ============================================================================
-- EVENT HOOKS
-- ============================================================================

--[[
    Hook OnClothingUpdated to keep mask cache fresh.
    This fires whenever any character's clothing changes (equip, unequip, dirty/bloody).
    Much more efficient than polling getWornItems() every frame.
]]
local function onClothingUpdated(character)
    if not character then return end
    
    -- Update cache for this character
    TAZC_Anonymity.updateMaskCache(character)
end

-- Register the hook
Events.OnClothingUpdated.Add(onClothingUpdated)
dbg("OnClothingUpdated hook registered for mask cache")

return TAZC_Anonymity
