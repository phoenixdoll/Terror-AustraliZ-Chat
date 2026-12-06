--[[
================================================================================
    Terror AustraliZ Chat - Dog Nameplate (CompanionDogs compatibility)

    CompanionDogs (Workshop 3740052292, a third-party ALPHA mod we don't own)
    draws its own always-on name tag above every companion dog
    (CompanionDogs_NameTags.lua's ISCDNameTag). We can't patch that class
    directly -- it's a `local` inside that mod's own file, never exposed on
    the global CompanionDogs table, so there's nothing of its UI element to
    require() or monkey-patch from here. What IS public is CD.Settings
    (shared/CompanionDogs/CompanionDogs_Settings.lua) and a handful of data
    accessors (CD.data, CD.regCompanions, CD.breedNoun, CD.dist2D) -- all
    real globals under the CompanionDogs table, not file-locals, and the
    same ones that mod's own code uses internally.

    So instead of hooking their render path, this: (1) turns off their
    native name line via the public CD.Settings.setShowNames(false) --
    leaves every OTHER status line (alert bands, hunting/feeding feedback)
    untouched, since those aren't part of what was asked for, and (2) draws
    our OWN name-only tag, shown only while hovering, the same "hover-only"
    behaviour TAZC_Bio's player nameplate now has (NameplateHoverOnly).

    Entirely a no-op if CompanionDogs isn't installed, or if
    DogNameplateHoverOnly is off (CompanionDogs is left to its own default
    behaviour in that case).

    Author: 5tac3
    License: MIT
================================================================================
]]

local TAZC_Core = require("TAZC_Core")
local TAZC_Config = require("TAZC_Config")
local TAZC_Bio = require("TAZC_Bio")

local dbg = TAZC_Core.debugger("DOGNAME")

local TAZC_DogNameplate = {}

local safeGet = TAZC_Core.safeGet

local function hoverOnlyEnabled()
    return TAZC_Config.liveSandbox("DogNameplateHoverOnly", TAZC_Config.DogNameplate.hoverOnly)
end

-- ============================================================================
-- SUPPRESS COMPANIONDOGS' OWN NAME LINE
-- ============================================================================

-- One-way: this flips CompanionDogs' own per-client saved setting to false
-- and leaves it there. If DogNameplateHoverOnly is later turned off
-- mid-session (a live sandbox change), the client just stops drawing ITS
-- OWN tag (see onTick below) -- it does NOT flip CompanionDogs.Settings
-- back to true, so a player would see no dog name at all (native or ours)
-- until they re-enable it themselves from that mod's own settings menu.
-- Acceptable: this is a staff-configured toggle, not something flipped
-- casually mid-session.
local suppressedNativeNames = false

local function suppressNativeNamesOnce()
    if suppressedNativeNames then return end
    if not CompanionDogs or not CompanionDogs.Settings or not CompanionDogs.Settings.setShowNames then return end
    if not hoverOnlyEnabled() then return end

    TAZC_Core.safeExec(function() CompanionDogs.Settings.setShowNames(false) end)
    suppressedNativeNames = true
    dbg("suppressNativeNamesOnce: CompanionDogs native name line turned off")
end

-- ============================================================================
-- OUR OWN HOVER-ONLY NAME TAG
-- ============================================================================

local DOG_TAG_CONFIG = {
    font = UIFont.Small,
    color = {1.0, 1.0, 1.0, 1.0},
    shadowColor = {0, 0, 0, 0.7},
    offsetY = 55,                 -- Lower than the player nameplate (110) -- dogs are smaller sprites.
    yAdjust = 0,
    maxDistance = 15,             -- Tiles -- same as the player nameplate's own radius.
    -- Same approximate standing-character hitbox idea as TAZC_Bio's
    -- isMouseOverTarget, just smaller -- a dog's sprite is smaller than a
    -- person's.
    hoverHalfWidth = 16,
    hoverHeight = 55,
}

local TAZC_DogNameTag = ISPanel:derive("TAZC_DogNameTag")

function TAZC_DogNameTag:initialise()
    ISPanel.initialise(self)
end

function TAZC_DogNameTag:onMouseDown(x, y) return false end
function TAZC_DogNameTag:onMouseUp(x, y) return false end
function TAZC_DogNameTag:onRightMouseDown(x, y) return false end
function TAZC_DogNameTag:onRightMouseUp(x, y) return false end
function TAZC_DogNameTag:onMouseMove(dx, dy) return false end
function TAZC_DogNameTag:onMouseMoveOutside(dx, dy) return false end
function TAZC_DogNameTag:isMouseOver() return false end

function TAZC_DogNameTag:prerender()
    self.show = false
    local dog = self.dog
    if not dog then return end

    local isInWorld = safeGet(function() return dog:isExistInTheWorld() end, false)
    local isDead = safeGet(function() return dog:isDead() end, true)
    if not isInWorld or isDead then return end

    local localPlayer = getPlayer()
    if not localPlayer then return end

    if not TAZC_Bio._isMouseOverTarget(dog, DOG_TAG_CONFIG.hoverHalfWidth, DOG_TAG_CONFIG.hoverHeight) then
        return
    end

    local name = safeGet(function()
        return (CompanionDogs and CompanionDogs.data(dog).name) or nil
    end, nil)
    if not name or name == "" then
        name = safeGet(function() return CompanionDogs and CompanionDogs.breedNoun(dog) end, nil)
    end
    if not name or name == "" then return end

    local textManager = getTextManager()
    local width = textManager:MeasureStringX(DOG_TAG_CONFIG.font, name) + 20
    local height = textManager:getFontHeight(DOG_TAG_CONFIG.font)

    local x, y = TAZC_Bio._screenPosition(dog, width, height, DOG_TAG_CONFIG.offsetY, DOG_TAG_CONFIG.yAdjust)
    if not x or not y then return end

    self:setX(x)
    self:setY(y)
    self:setWidth(width)
    self:setHeight(height)
    self.name = name
    self.show = true
end

function TAZC_DogNameTag:render()
    if not self.show or not self.name then return end
    local c = DOG_TAG_CONFIG.color
    local sc = DOG_TAG_CONFIG.shadowColor
    local cx = self:getWidth() / 2
    self:drawTextCentre(self.name, cx + 1, 1, sc[1], sc[2], sc[3], sc[4], DOG_TAG_CONFIG.font)
    self:drawTextCentre(self.name, cx, 0, c[1], c[2], c[3], c[4], DOG_TAG_CONFIG.font)
end

function TAZC_DogNameTag:new()
    local o = ISPanel:new(0, 0, 1, 1)
    setmetatable(o, self)
    self.__index = self
    o.dog = nil
    o.show = false
    o.backgroundColor = {r = 0, g = 0, b = 0, a = 0}
    o.borderColor = {r = 0, g = 0, b = 0, a = 0}
    return o
end

-- ============================================================================
-- POOL + SCAN (mirrors CompanionDogs_NameTags.lua's own tagSlot/gatherCompanions
-- pattern -- same engine, same shape, just built from CD's PUBLIC accessors
-- instead of its file-local pool/class)
-- ============================================================================

local pool = {}

local function tagSlot(index)
    local o = pool[index]
    if not o then
        o = TAZC_DogNameTag:new()
        o:initialise()
        o:addToUIManager()
        pool[index] = o
    end
    return o
end

local function gatherNearbyCompanions(player)
    local out = {}
    if not CompanionDogs or not CompanionDogs.regCompanions or not CompanionDogs.dist2D then return out end

    local comps = safeGet(function() return CompanionDogs.regCompanions() end, nil)
    if not comps then return out end

    local pz = safeGet(function() return math.floor(player:getZ()) end, nil)
    if not pz then return out end

    for i = 1, #comps do
        local a = comps[i]
        local ok = safeGet(function()
            return a:isExistInTheWorld() and not a:isDead()
                and math.floor(a:getZ()) == pz
                and CompanionDogs.dist2D(a, player) <= DOG_TAG_CONFIG.maxDistance
        end, false)
        if ok then out[#out + 1] = a end
    end
    return out
end

local SCAN_TICKS = 10
local scanTick = 0

local function onTick()
    if not CompanionDogs then return end
    suppressNativeNamesOnce()
    if not hoverOnlyEnabled() then
        -- Shim disabled: clear our own tags and leave CompanionDogs alone.
        for _, o in pairs(pool) do o.dog = nil end
        return
    end

    scanTick = scanTick + 1
    if scanTick < SCAN_TICKS then return end
    scanTick = 0

    local player = getPlayer()
    if not player then return end

    local dogs = gatherNearbyCompanions(player)
    for i, dog in ipairs(dogs) do
        tagSlot(i).dog = dog
    end
    for j = #dogs + 1, #pool do pool[j].dog = nil end
end

if isClient() or not isServer() then
    Events.OnTick.Add(onTick)
end

return TAZC_DogNameplate
