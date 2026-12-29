local common = require("mer.justDropIt.common")
local config = require('mer.justDropIt.config')
local orient = require("mer.justDropIt.orient")

local modName = config.modName

local deathAnimations = {
    [tes3.animationGroup.deathKnockDown] = true,
    [tes3.animationGroup.deathKnockOut] = true,
    [tes3.animationGroup.death1] = true,
    [tes3.animationGroup.death2] = true,
    [tes3.animationGroup.death3] = true,
    [tes3.animationGroup.death4] = true,
    [tes3.animationGroup.death5] = true,
}
local validObjectTypes = {
    [tes3.objectType.creature]=true,
    [tes3.objectType.npc]=true
}

--Initialisation
local dropContactClearance = 0.1
local function onItemDrop(e)
    if config.mcmConfig.enabled then
        common.logger:debug("Orienting %s on itemDropped", e.reference)
        -- Start just above the native contact point so rounding cannot skip the support.
        orient.orientRefToGround{ ref = e.reference, offset = dropContactClearance }
    end
end
event.register("itemDropped", onItemDrop, { priority = 10 })

---@param e playGroupEventData
local function onNPCDying(e)
    if config.mcmConfig.enabled and config.mcmConfig.orientOnDeath then
        if deathAnimations[e.group] then
            if not e.reference.data.justDropItOrientedOnDeath then
                common.logger:debug("Orienting %s on death", e.reference)
                local result = orient.getGroundBelowRef({ref = e.reference, offset = 0})
                if result then
                    orient.orientRef(e.reference, result)
                    e.reference.data.justDropItOrientedOnDeath = true
                end
            end
        end
    end
end
event.register("playGroup", onNPCDying)

--Reset orientation when ref is resurrected manually
---@param e mobileActivatedEventData
local function onRefResurrected(e)
    if validObjectTypes[e.reference.baseObject.objectType] then
        common.logger:debug("Restoring vertical orientation of %s on referenceActivated", e.reference)
        orient.resetXYOrientation(e.reference)
        e.reference.data.justDropItOrientedOnDeath = nil
    end
end
event.register("mobileActivated", onRefResurrected)

---@param object tes3object|tes3light
local function isCarryable(object)
    local unCarryableTypes = {
        [tes3.objectType.light] = true,
        [tes3.objectType.container] = true,
        [tes3.objectType.static] = true,
        [tes3.objectType.door] = true,
        [tes3.objectType.activator] = true,
        [tes3.objectType.npc] = true,
        [tes3.objectType.creature] = true,
    }
    if object then
        if object.canCarry then
            return true
        end
        local objType = object.objectType
        if unCarryableTypes[objType] then
            return false
        end
        return true
    end
end

local exteriorCellSize = 8192
local contactProbeLength = 2 * dropContactClearance

local function isFinite(value)
    return value > -math.huge and value < math.huge
end

local function captureTransform(ref)
    return {
        handle = tes3.makeSafeObjectHandle(ref),
        position = ref.position:copy(),
        orientation = ref.orientation:copy(),
        scale = ref.scale,
    }
end

local function getUnmovedReference(snapshot)
    local ref = snapshot.handle:getObject()
    if ref and ref.sceneNode and not ref.deleted
        and ref.position:distance(snapshot.position) == 0
        and ref.orientation:distance(snapshot.orientation) == 0
        and ref.scale == snapshot.scale then
        return ref
    end
end

local modelAxes = { "x", "y", "z" }
local function getStackBottomOffset(ref)
    local up = ref.sceneNode.worldTransform.rotation.z
    local bounds = ref.object.boundingBox
    if not (isFinite(up.x) and isFinite(up.y) and isFinite(up.z)) then return end
    -- Keep Just Drop It's base convention for upright items on slopes.
    if up.z > 0.6 then
        return bounds.min.z * ref.scale
    end
    -- A sideways placement is supported by the nearly horizontal model face.
    for _, axis in ipairs(modelAxes) do
        local alignment = up[axis]
        if math.abs(alignment) >= 0.9999 then
            local face = alignment > 0 and bounds.min[axis] or -bounds.max[axis]
            return face * ref.scale, true
        end
    end
end

local function findGroundForStackItem(ref, maxDistance)
    local bottomOffset, keepOrientation = getStackBottomOffset(ref)
    if not bottomOffset then return end
    local bottom = ref.position.z + bottomOffset
    if not isFinite(bottom) then return end
    return orient.getGroundBelowRef{
        ref = ref,
        offset = bottomOffset + dropContactClearance,
        maxDistance = maxDistance,
        downwardOnly = true,
    }, bottom, keepOrientation and bottomOffset
end

local function captureSupportedItems(support, processed)
    local items = {}
    local node = support.sceneNode
    if not node then return items end

    local center = node.worldBoundOrigin
    local radius = node.worldBoundRadius + dropContactClearance
    if not (radius > 0 and isFinite(radius) and isFinite(center.x) and isFinite(center.y) and isFinite(center.z)) then
        return items
    end
    local minX, maxX = center.x - radius, center.x + radius
    local minY, maxY = center.y - radius, center.y + radius

    local function checkCell(cell)
        for ref in cell:iterateReferences() do
            local pos = ref.position
            if ref ~= support and not (processed and processed[ref]) and ref.sceneNode
                and pos.x >= minX and pos.x <= maxX and pos.y >= minY and pos.y <= maxY
                and isCarryable(ref.baseObject) then
                -- Require the actual supporting surface to touch the item's base.
                local result, bottom = findGroundForStackItem(ref, contactProbeLength)
                if result and result.reference == support
                    and math.abs(bottom - result.intersection.z) <= dropContactClearance then
                    table.insert(items, captureTransform(ref))
                end
            end
        end
    end

    local cell = support.cell
    if not cell then return items end
    checkCell(cell)
    if not cell.isInterior then
        for _, neighbor in pairs(tes3.getActiveCells()) do
            if neighbor ~= cell and not neighbor.isInterior
                and neighbor.gridX >= math.floor(minX / exteriorCellSize)
                and neighbor.gridX <= math.floor(maxX / exteriorCellSize)
                and neighbor.gridY >= math.floor(minY / exteriorCellSize)
                and neighbor.gridY <= math.floor(maxY / exteriorCellSize) then
                checkCell(neighbor)
            end
        end
    end
    table.sort(items, function(a, b) return a.position.z < b.position.z end)
    return items
end

local function dropUnsupportedItems(items, processed)
    for _, item in ipairs(items) do
        local ref = getUnmovedReference(item)
        if ref and not processed[ref] then
            processed[ref] = true
            local ground, bottom, sideOffset = findGroundForStackItem(ref)
            if ground and isFinite(ground.intersection.z)
                and bottom - ground.intersection.z > dropContactClearance then
                -- MWSE reuses the pick record storage for the next ray test.
                local landing = {
                    intersection = ground.intersection:copy(),
                    normal = ground.normal:copy(),
                    reference = ground.reference,
                }
                local supportedItems = captureSupportedItems(ref, processed)
                if sideOffset then
                    orient.positionRef(ref, landing, sideOffset)
                else
                    orient.applyGroundResult(ref, landing)
                end
                dropUnsupportedItems(supportedItems, processed)
            end
        end
    end
end

local function captureStack(ref)
    if config.mcmConfig.enabled and ref and ref.sceneNode and isCarryable(ref.baseObject) then
        local items = captureSupportedItems(ref)
        if #items > 0 then
            return { support = captureTransform(ref), items = items }
        end
    end
end

local function settleStack(stack)
    if config.mcmConfig.enabled and stack and not getUnmovedReference(stack.support) then
        dropUnsupportedItems(stack.items, {})
    end
end

event.register("convertReferenceToItem", function(e)
    local stack = captureStack(e.reference)
    if stack then
        timer.delayOneFrame(function() settleStack(stack) end)
    end
end)

local placement
event.register("CraftingFramework:StartPlacement", function(e)
    placement = { handle = e.handle, stack = captureStack(e.reference) }
end)
event.register("CraftingFramework:EndPlacement", function(e)
    if placement and placement.handle == e.handle then
        local stack = placement.stack
        placement = nil
        settleStack(stack)
    end
end)

--MCM MENU
local function registerModConfig()
    local template = mwse.mcm.createTemplate{ name = modName }
    template:saveOnClose(modName, config.mcmConfig)
    template:register()

    local settings = template:createSideBarPage("Settings")
    settings.description = config.modDescription

    settings:createOnOffButton{
        label = string.format("Enable %s", modName),
        description = "Turn the mod on or off.",
        variable = mwse.mcm.createTableVariable{id = "enabled", table = config.mcmConfig}
    }

    settings:createDropdown{
        label = "Log Level",
        description = "Set the logging level for mwse.log. Keep on INFO unless you are debugging.",
        options = {
            { label = "TRACE", value = "TRACE"},
            { label = "DEBUG", value = "DEBUG"},
            { label = "INFO", value = "INFO"},
            { label = "ERROR", value = "ERROR"},
            { label = "NONE", value = "NONE"},
        },
        variable =  mwse.mcm.createTableVariable{ id = "logLevel", table = config.mcmConfig },
        callback = function(self)
            common.logger:setLogLevel(self.variable.value)
        end
    }

    settings:createOnOffButton{
        label = "Orient Corpses on Death",
        description = "Orients the corpses of creatures and NPCs when they die. Death animations are extremely buggy in Morrowind, and this setting doesn't fix all the bugginess. So don't come complaining to me when a cliff racer falls through a rock or a guar hovers 3 feet over one. These are vanilla bugs and there's only so much I can do!",
        variable = mwse.mcm.createTableVariable{id = "orientOnDeath", table = config.mcmConfig}
    }

    settings:createOnOffButton{
        label = string.format("Ignore Non-Static Ground Orientation"),
        description = "If this is enabled, items will remain upright when placed on a non-static mesh. Default: Off",
        variable = mwse.mcm.createTableVariable{id = "noOrientNonStatic", table = config.mcmConfig}
    }

    settings:createSlider{
        label = "Max Orientation Steepness for Flat Objects",
        description = "Determines how many degrees an object will be rotated to orient with the ground it's being placed on. This is for objects whose height is smaller than its width and depth. Recommended: 40",
        variable = mwse.mcm.createTableVariable{ id = "maxSteepnessFlat", table = config.mcmConfig},
        max = 180
    }

    settings:createSlider{
        label = "Max Orientation Steepness for Tall Objects",
        description = "Determines how many degrees an object will be rotated to orient with the ground it's being placed on. This is for objects whose height is larger than its width or depth. Recommended: 5",
        variable = mwse.mcm.createTableVariable{ id = "maxSteepnessTall", table = config.mcmConfig},
        max = 180
    }


    template:createExclusionsPage{
        label = "Mod Blacklist",
        description = "Add plugins to the blacklist, so any items added by the mod are not affected. ",
        variable = mwse.mcm.createTableVariable{ id = "blacklist", table = config.mcmConfig},
        filters = {
            {
                label = "Plugins",
                type = "Plugin"
            }
        }
    }
end
event.register("modConfigReady", registerModConfig)

