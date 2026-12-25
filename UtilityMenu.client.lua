--[[
	UtilityMenu - single client-side LocalScript (official Roblox APIs only)

	PLACE IN : StarterPlayer > StarterPlayerScripts  (a LocalScript)
	TAGS     : enemies -> CollectionService tag "FarmableEnemy" (on the enemy Model)
	           loot    -> tags listed in CONFIG.LootTags ("LootChest", "DevilFruit", ...)
	HOOKS    : attackTarget(target) and collectLoot(item) in the INTEGRATION POINTS section.
]]

--------------------------------------------------------------------------------
-- CONFIGURATION
--------------------------------------------------------------------------------
local CONFIG = {
	MenuToggleKey = Enum.KeyCode.RightShift,
	MenuTitle = "Utility Menu",
	GuiName = "UtilityMenu_Client",
	MenuWidth = 300,
	MenuMaxHeight = 440,
	NotificationSeconds = 3,
	MaxNotifications = 4,

	-- Default = starting slider value. Fallback = value restored if the original is unknown.
	WalkSpeed = { Min = 8, Max = 120, Default = 32, Fallback = 16 },
	JumpPower = { Min = 25, Max = 300, Default = 100 },
	JumpHeight = { Min = 3, Max = 80, Default = 20 },

	EnemyHoverDistance = 10, -- studs above the enemy
	FaceTargetPitch = true, -- true: look straight at the target, false: rotate horizontally only
	EnemyTag = "FarmableEnemy",
	EnemyFallbackFolder = "Enemies", -- path under Workspace, e.g. "Map.Enemies"
	AttackInterval = 0.25, -- minimum seconds between attackTarget calls

	LootTags = { "LootChest", "DevilFruit" }, -- add more tags here
	LootStopDistance = 5, -- studs from the item
	LootCollectTimeout = 4, -- seconds to wait after arriving before skipping an item
	LootIgnoreSeconds = 15, -- how long a skipped item is ignored

	TweenSpeed = 60, -- studs per second
	TweenSegmentSeconds = 1, -- long trips are split so the target is re-evaluated
	HoldTolerance = 6, -- closer than this -> hold position instead of tweening
	SearchInterval = 0.5, -- seconds between target searches while waiting
	ErrorBackoff = 1,

	FullBright = {
		Brightness = 2,
		Ambient = Color3.fromRGB(150, 150, 150),
		OutdoorAmbient = Color3.fromRGB(150, 150, 150),
		ExposureCompensation = 0.3,
		GlobalShadows = false,
	},

	FixLag = {
		FogEnd = 100000,
		ScanBatchSize = 400, -- instances processed per frame during the initial scan
		SimplifiedMaterial = Enum.Material.SmoothPlastic,
		SimplifyMaterials = {
			Enum.Material.Brick, Enum.Material.Cobblestone, Enum.Material.Concrete,
			Enum.Material.CorrodedMetal, Enum.Material.DiamondPlate, Enum.Material.Fabric,
			Enum.Material.Foil, Enum.Material.Granite, Enum.Material.Grass, Enum.Material.Marble,
			Enum.Material.Metal, Enum.Material.Pebble, Enum.Material.Sand, Enum.Material.Slate,
			Enum.Material.Wood, Enum.Material.WoodPlanks, Enum.Material.Glass,
		},
	},

	ESP = {
		ShowNames = true,
		ShowHealth = true,
		ShowDistance = true,
		HideSameTeam = false,
		UpdateInterval = 0.25,
		EnemyColor = Color3.fromRGB(255, 80, 80),
		AllyColor = Color3.fromRGB(90, 210, 130),
		HealthHigh = Color3.fromRGB(90, 220, 120),
		HealthLow = Color3.fromRGB(240, 70, 70),
		TextColor = Color3.fromRGB(255, 255, 255),
	},

	Theme = {
		Background = Color3.fromRGB(24, 26, 33),
		Panel = Color3.fromRGB(35, 38, 48),
		Accent = Color3.fromRGB(88, 140, 255),
		Text = Color3.fromRGB(235, 238, 245),
		Muted = Color3.fromRGB(150, 156, 170),
		On = Color3.fromRGB(70, 190, 120),
		Off = Color3.fromRGB(64, 68, 82),
		Error = Color3.fromRGB(200, 65, 65),
		Warning = Color3.fromRGB(205, 140, 40),
		Success = Color3.fromRGB(50, 150, 95),
		Info = Color3.fromRGB(60, 90, 160),
	},
}

local T = CONFIG.Theme

--------------------------------------------------------------------------------
-- SERVICES
--------------------------------------------------------------------------------
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local CollectionService = game:GetService("CollectionService")
local Lighting = game:GetService("Lighting")
local Debris = game:GetService("Debris")
local Workspace = game:GetService("Workspace")

local localPlayer = Players.LocalPlayer
local playerGui = localPlayer:WaitForChild("PlayerGui")

--------------------------------------------------------------------------------
-- CORE UTILITIES: events, notifications, error reporting, janitor
--------------------------------------------------------------------------------
local function newEvent()
	local callbacks = {}
	local event = {}
	function event.connect(callback)
		table.insert(callbacks, callback)
		return function()
			local index = table.find(callbacks, callback)
			if index then
				table.remove(callbacks, index)
			end
		end
	end
	function event.fire(...)
		for _, callback in ipairs(table.clone(callbacks)) do
			task.spawn(callback, ...)
		end
	end
	return event
end

local Notify = { send = function(_text, _kind) end } -- replaced when the UI exists
local throttleTimes = {}

local function warnThrottled(key, text, kind)
	local now = os.clock()
	if now - (throttleTimes[key] or -math.huge) < 5 then
		return
	end
	throttleTimes[key] = now
	Notify.send(text, kind or "warning")
end

local function reportError(context, err)
	local message = tostring(err)
	warn(("[UtilityMenu] %s: %s"):format(context, message))
	warnThrottled(context .. message, ("%s: %s"):format(context, string.sub(message, 1, 90)), "error")
end

local function guarded(context, callback, ...)
	local ok, result = pcall(callback, ...)
	if not ok then
		reportError(context, result)
	end
	return ok, result
end

local Janitor = {}
Janitor.__index = Janitor

function Janitor.new()
	return setmetatable({ items = {} }, Janitor)
end

function Janitor:add(item)
	table.insert(self.items, item)
	return item
end

local function dispose(item)
	local kind = typeof(item)
	if kind == "RBXScriptConnection" then
		item:Disconnect()
	elseif kind == "function" then
		item()
	elseif kind == "thread" then
		if coroutine.status(item) ~= "dead" and item ~= coroutine.running() then
			task.cancel(item)
		end
	elseif kind == "Instance" then
		if item:IsA("TweenBase") then
			item:Cancel()
		end
		item:Destroy()
	elseif kind == "table" and getmetatable(item) == Janitor then
		item:cleanup()
	end
end

function Janitor:cleanup() -- reverse order, reusable afterwards
	local items = self.items
	self.items = {}
	for index = #items, 1, -1 do
		local ok, err = pcall(dispose, items[index])
		if not ok then
			reportError("Cleanup", err)
		end
	end
end

local rootJanitor = Janitor.new()

--------------------------------------------------------------------------------
-- CHARACTER TRACKING
--------------------------------------------------------------------------------
local Character = { model = nil, humanoid = nil, root = nil, added = newEvent() }

function Character.getRoot() -- returns root, humanoid only while the character is alive
	local humanoid, root = Character.humanoid, Character.root
	if humanoid and root and root.Parent and humanoid.Health > 0 then
		return root, humanoid
	end
	return nil, nil
end

local function bindCharacter(model)
	Character.model, Character.humanoid, Character.root = nil, nil, nil
	local humanoid = model:WaitForChild("Humanoid", 15)
	local root = model:WaitForChild("HumanoidRootPart", 15)
	if localPlayer.Character ~= model then
		return -- replaced while waiting
	end
	if not humanoid or not root then
		reportError("Character", "Humanoid or HumanoidRootPart not found")
		return
	end
	Character.model, Character.humanoid, Character.root = model, humanoid, root
	Character.added.fire(model, humanoid, root)
end

local function startCharacterTracking()
	rootJanitor:add(localPlayer.CharacterAdded:Connect(function(model)
		task.spawn(guarded, "Character", bindCharacter, model)
	end))
	rootJanitor:add(localPlayer.CharacterRemoving:Connect(function()
		Character.model, Character.humanoid, Character.root = nil, nil, nil
	end))
	if localPlayer.Character then
		task.spawn(guarded, "Character", bindCharacter, localPlayer.Character)
	end
end

-- Runs handler(humanoid, root, scope) for the current and every future character.
-- `scope` is cleaned on respawn and when the session ends.
local function perCharacter(session, handler)
	local scope = Janitor.new()
	local function bind(_model, humanoid, root)
		scope:cleanup()
		handler(humanoid, root, scope)
	end
	session.janitor:add(scope)
	session.janitor:add(Character.added.connect(bind))
	if Character.humanoid then
		bind(Character.model, Character.humanoid, Character.root)
	end
end

--------------------------------------------------------------------------------
-- PROPERTY OVERRIDES (layered, so Fix Lag and Full Bright never fight each other)
--------------------------------------------------------------------------------
local Overrides = {}
local overrideStore = setmetatable({}, { __mode = "k" }) -- instance -> property -> entry
local ownerBatches = {} -- owner -> weak set of instances

local function readProperty(instance, property)
	return instance[property]
end

local function writeProperty(instance, property, value)
	instance[property] = value
end

local function applyEntry(instance, property, entry)
	local value = entry.original
	local top = entry.claims[#entry.claims]
	if top then
		value = top.value
	end
	local ok, err = pcall(writeProperty, instance, property, value)
	if not ok then
		reportError("Set " .. property, err)
	end
end

local function removeClaim(entry, owner, batch)
	for index, claim in ipairs(entry.claims) do
		if claim.owner == owner and (batch == nil or claim.batch == batch) then
			table.remove(entry.claims, index)
			return true
		end
	end
	return false
end

function Overrides.claim(owner, instance, property, value)
	local properties = overrideStore[instance]
	if not properties then
		properties = {}
		overrideStore[instance] = properties
	end
	local entry = properties[property]
	if not entry then
		local ok, current = pcall(readProperty, instance, property)
		if not ok then
			reportError("Read " .. property, current)
			return false
		end
		entry = { original = current, claims = {} }
		properties[property] = entry
	end
	local batch = ownerBatches[owner]
	if not batch then
		batch = setmetatable({}, { __mode = "k" })
		ownerBatches[owner] = batch
	end
	batch[instance] = true
	removeClaim(entry, owner, nil)
	table.insert(entry.claims, { owner = owner, value = value, batch = batch })
	applyEntry(instance, property, entry)
	return true
end

function Overrides.releaseAll(owner, yieldEvery)
	local batch = ownerBatches[owner]
	if not batch then
		return
	end
	ownerBatches[owner] = nil -- claims made while we restore belong to a new batch
	local count = 0
	for instance in pairs(batch) do
		local properties = overrideStore[instance]
		for property, entry in pairs(properties or {}) do
			if removeClaim(entry, owner, batch) then
				applyEntry(instance, property, entry)
				if #entry.claims == 0 then
					properties[property] = nil
				end
			end
		end
		count += 1
		if yieldEvery and count % yieldEvery == 0 then
			RunService.Heartbeat:Wait()
		end
	end
end

--------------------------------------------------------------------------------
-- NOCLIP (reference counted: several features can request it at once)
--------------------------------------------------------------------------------
local Noclip = { requests = {}, count = 0, parts = {}, originals = {}, janitor = nil, characterJanitor = nil }

local function trackPart(instance)
	if instance:IsA("BasePart") and Noclip.parts[instance] == nil then
		Noclip.originals[instance] = instance.CanCollide
		Noclip.parts[instance] = true
	end
end

local function untrackPart(instance)
	Noclip.parts[instance] = nil
	Noclip.originals[instance] = nil
end

local function bindNoclipCharacter(model)
	Noclip.characterJanitor:cleanup()
	Noclip.parts, Noclip.originals = {}, {}
	for _, descendant in ipairs(model:GetDescendants()) do
		trackPart(descendant)
	end
	Noclip.characterJanitor:add(model.DescendantAdded:Connect(trackPart))
	Noclip.characterJanitor:add(model.DescendantRemoving:Connect(untrackPart))
end

local function enforceNoclip()
	for part in pairs(Noclip.parts) do
		if part.CanCollide then
			part.CanCollide = false
		end
	end
end

local function enableNoclip()
	Noclip.janitor = Janitor.new()
	Noclip.characterJanitor = Janitor.new()
	Noclip.janitor:add(Noclip.characterJanitor)
	Noclip.janitor:add(RunService.Stepped:Connect(enforceNoclip))
	Noclip.janitor:add(Character.added.connect(bindNoclipCharacter))
	if Character.model then
		bindNoclipCharacter(Character.model)
	end
end

local function disableNoclip()
	Noclip.janitor:cleanup()
	for part, original in pairs(Noclip.originals) do
		if part.Parent then
			part.CanCollide = original
		end
	end
	Noclip.parts, Noclip.originals = {}, {}
end

function Noclip.request(owner)
	if Noclip.requests[owner] then
		return
	end
	Noclip.requests[owner] = true
	Noclip.count += 1
	if Noclip.count == 1 then
		enableNoclip()
	end
end

function Noclip.release(owner)
	if not Noclip.requests[owner] then
		return
	end
	Noclip.requests[owner] = nil
	Noclip.count -= 1
	if Noclip.count == 0 then
		disableNoclip()
	end
end

--------------------------------------------------------------------------------
-- STATE: selection, settings, status
--------------------------------------------------------------------------------
local Selection = { enemyType = nil, lootTags = {} }
local Settings = { hideSameTeam = CONFIG.ESP.HideSameTeam }
local Status = { values = {}, changed = newEvent() }

function Status.set(id, text)
	if Status.values[id] ~= text then
		Status.values[id] = text
		Status.changed.fire(id, text)
	end
end

--------------------------------------------------------------------------------
-- TARGET CACHES (event driven, never scan the whole Workspace per frame)
--------------------------------------------------------------------------------
local EnemyIndex = {
	tagged = {},
	folderModels = {},
	folder = nil,
	pending = false,
	changed = newEvent(),
	folderJanitor = Janitor.new(),
}

local function markEnemiesChanged()
	if EnemyIndex.pending then
		return
	end
	EnemyIndex.pending = true
	task.defer(function()
		EnemyIndex.pending = false
		EnemyIndex.changed.fire()
	end)
end

local function addFolderHumanoid(descendant)
	local owner = descendant.Parent
	if descendant:IsA("Humanoid") and owner and owner:IsA("Model") then
		EnemyIndex.folderModels[owner] = true
		markEnemiesChanged()
	end
end

local function removeFolderHumanoid(descendant)
	if descendant:IsA("Humanoid") and EnemyIndex.folderModels[descendant.Parent] then
		EnemyIndex.folderModels[descendant.Parent] = nil
		markEnemiesChanged()
	end
end

local function resolvePath(root, path)
	local node = root
	for name in string.gmatch(path, "[^%.]+") do
		node = node and node:FindFirstChild(name)
	end
	return node
end

function EnemyIndex.ensureFolderWatch()
	if EnemyIndex.folder and EnemyIndex.folder.Parent then
		return
	end
	local folder = resolvePath(Workspace, CONFIG.EnemyFallbackFolder)
	if not folder then
		return
	end
	EnemyIndex.folderJanitor:cleanup()
	EnemyIndex.folder = folder
	EnemyIndex.folderModels = {}
	for _, descendant in ipairs(folder:GetDescendants()) do
		addFolderHumanoid(descendant)
	end
	EnemyIndex.folderJanitor:add(folder.DescendantAdded:Connect(addFolderHumanoid))
	EnemyIndex.folderJanitor:add(folder.DescendantRemoving:Connect(removeFolderHumanoid))
end

function EnemyIndex.start()
	local tag = CONFIG.EnemyTag
	local function addTagged(instance)
		if instance:IsA("Model") then
			EnemyIndex.tagged[instance] = true
			markEnemiesChanged()
		end
	end
	for _, instance in ipairs(CollectionService:GetTagged(tag)) do
		addTagged(instance)
	end
	rootJanitor:add(CollectionService:GetInstanceAddedSignal(tag):Connect(addTagged))
	rootJanitor:add(CollectionService:GetInstanceRemovedSignal(tag):Connect(function(instance)
		EnemyIndex.tagged[instance] = nil
		markEnemiesChanged()
	end))
	rootJanitor:add(EnemyIndex.folderJanitor)
end

function EnemyIndex.active() -- tagged enemies first, folder fallback otherwise
	if next(EnemyIndex.tagged) ~= nil then
		return EnemyIndex.tagged
	end
	EnemyIndex.ensureFolderWatch()
	return EnemyIndex.folderModels
end

local function getLivingHumanoid(model)
	if not model.Parent or not model:IsDescendantOf(Workspace) then
		return nil
	end
	local humanoid = model:FindFirstChildOfClass("Humanoid")
	if humanoid and humanoid.Health > 0 then
		return humanoid
	end
	return nil
end

function EnemyIndex.typeNames()
	local seen, names = {}, {}
	for model in pairs(EnemyIndex.active()) do
		if not seen[model.Name] and getLivingHumanoid(model) then
			seen[model.Name] = true
			table.insert(names, model.Name)
		end
	end
	table.sort(names)
	return names
end

function EnemyIndex.nearest(typeName, origin)
	local best, bestDistance = nil, math.huge
	for model in pairs(EnemyIndex.active()) do
		if model.Name == typeName and getLivingHumanoid(model) then
			local distance = (model:GetPivot().Position - origin).Magnitude
			if distance < bestDistance then
				best, bestDistance = model, distance
			end
		end
	end
	return best
end

local LootIndex = { byTag = {}, ignored = setmetatable({}, { __mode = "k" }) }

local function isLootValid(item)
	return item.Parent ~= nil and item:IsDescendantOf(Workspace)
end

function LootIndex.start()
	for _, tag in ipairs(CONFIG.LootTags) do
		local set = {}
		LootIndex.byTag[tag] = set
		local function add(instance)
			if instance:IsA("PVInstance") then
				set[instance] = true
			end
		end
		for _, instance in ipairs(CollectionService:GetTagged(tag)) do
			add(instance)
		end
		rootJanitor:add(CollectionService:GetInstanceAddedSignal(tag):Connect(add))
		rootJanitor:add(CollectionService:GetInstanceRemovedSignal(tag):Connect(function(instance)
			set[instance] = nil
		end))
	end
end

function LootIndex.nearest(selectedTags, origin)
	local now, best, bestDistance = os.clock(), nil, math.huge
	for tag in pairs(selectedTags) do
		for item in pairs(LootIndex.byTag[tag] or {}) do
			if isLootValid(item) and (LootIndex.ignored[item] or 0) < now then
				local distance = (item:GetPivot().Position - origin).Magnitude
				if distance < bestDistance then
					best, bestDistance = item, distance
				end
			end
		end
	end
	return best
end

--------------------------------------------------------------------------------
-- INTEGRATION POINTS: connect these two functions to your existing game systems
--------------------------------------------------------------------------------
-- Called repeatedly (every CONFIG.AttackInterval) while hovering above a living enemy.
-- Intentionally empty: no damage is fabricated and no RemoteEvent names are invented.
local function attackTarget(target) -- target: Model with a living Humanoid
	-- Example: call your game's own client-side combat function here.
	return false
end

-- Called once after arriving near an item. Use your game's legitimate interaction.
-- ProximityPrompt is handled through its official InputHoldBegin/InputHoldEnd API.
-- A ClickDetector cannot be triggered by official client APIs, so connect it to your own system.
local function collectLoot(item) -- item: BasePart or Model
	local prompt = item:FindFirstChildWhichIsA("ProximityPrompt", true)
	if prompt and prompt.Enabled then
		prompt:InputHoldBegin()
		task.wait(prompt.HoldDuration + 0.1)
		prompt:InputHoldEnd()
		return true
	end
	return false -- nothing to interact with yet
end

--------------------------------------------------------------------------------
-- MOVEMENT HELPERS shared by Auto Farm and Auto Loot
--------------------------------------------------------------------------------
local function cancelTween(session)
	if session.tween then
		session.tween:Cancel()
		session.tween = nil
	end
end

local function holdAt(root, goal)
	root.CFrame = goal
	root.AssemblyLinearVelocity = Vector3.zero
	root.AssemblyAngularVelocity = Vector3.zero
end

local function tweenToward(session, root, goal, distance, shouldStop)
	cancelTween(session) -- always cancel the previous tween first
	local fullTime = distance / CONFIG.TweenSpeed
	local duration = math.clamp(fullTime, 0.05, CONFIG.TweenSegmentSeconds)
	local segmentGoal = root.CFrame:Lerp(goal, math.min(duration / fullTime, 1))
	local tween = TweenService:Create(root, TweenInfo.new(duration, Enum.EasingStyle.Linear), { CFrame = segmentGoal })
	local finished = false
	local connection = tween.Completed:Connect(function()
		finished = true
	end)
	session.tween = tween
	tween:Play()
	while not finished and session.active and not shouldStop() do
		RunService.Heartbeat:Wait()
	end
	connection:Disconnect()
	if not finished then
		tween:Cancel()
	end
	session.tween = nil
	root.AssemblyLinearVelocity = Vector3.zero
end

-- Tween to the goal, then hold it every frame. goalFn() returns a CFrame (or nil to give up).
local function followGoal(session, goalFn, shouldStop, onHold)
	while session.active and not shouldStop() do
		local root = Character.getRoot()
		local goal = goalFn()
		if not root or not goal then
			break
		end
		local distance = (root.Position - goal.Position).Magnitude
		if distance > CONFIG.HoldTolerance then
			tweenToward(session, root, goal, distance, shouldStop)
		else
			holdAt(root, goal)
			onHold()
			RunService.Heartbeat:Wait()
		end
	end
	cancelTween(session)
end

--------------------------------------------------------------------------------
-- FEATURE: FIX LAG
--------------------------------------------------------------------------------
local DISABLEABLE_CLASSES = {}
for _, className in ipairs({
	"ParticleEmitter", "Trail", "Beam", "Smoke", "Fire", "Sparkles", "PointLight", "SpotLight",
	"SurfaceLight", "BloomEffect", "BlurEffect", "SunRaysEffect", "ColorCorrectionEffect",
	"DepthOfFieldEffect",
}) do
	DISABLEABLE_CLASSES[className] = true
end

local SIMPLIFY_SET = {}
for _, material in ipairs(CONFIG.FixLag.SimplifyMaterials) do
	SIMPLIFY_SET[material] = true
end

local PROTECTED_TAGS = { CONFIG.EnemyTag, table.unpack(CONFIG.LootTags) }
local nodeKindCache = setmetatable({}, { __mode = "k" })

local function hasProtectedTag(node)
	for _, tag in ipairs(PROTECTED_TAGS) do
		if CollectionService:HasTag(node, tag) then
			return true
		end
	end
	return false
end

-- "protected" = NPCs and tagged enemies/loot, "player" = player characters, "plain" = everything else
local function nodeKind(node)
	local kind = nodeKindCache[node]
	if kind then
		return kind
	end
	kind = "plain"
	if hasProtectedTag(node) then
		kind = "protected"
	elseif node:IsA("Model") and node:FindFirstChildOfClass("Humanoid") then
		kind = Players:GetPlayerFromCharacter(node) and "player" or "protected"
	end
	nodeKindCache[node] = kind
	return kind
end

local function isProtected(instance, allowPlayerModels)
	local node = instance
	while node and node ~= Workspace do
		if node:IsA("Model") or node:IsA("BasePart") then
			local kind = nodeKind(node)
			if kind == "protected" or (kind == "player" and not allowPlayerModels) then
				return true
			end
		end
		node = node.Parent
	end
	return false
end

local function hasInteraction(part)
	return part:FindFirstChildWhichIsA("ProximityPrompt") ~= nil or part:FindFirstChildWhichIsA("ClickDetector") ~= nil
end

local function simplifyPart(part)
	if part:IsA("Terrain") or not part.Anchored or part.Transparency >= 0.95 then
		return
	end
	if isProtected(part, false) or hasInteraction(part) then
		return
	end
	local material = part.Material
	if SIMPLIFY_SET[material] then
		if part.CustomPhysicalProperties == nil then
			-- keep friction/density identical to the old material so gameplay does not change
			Overrides.claim("FixLag", part, "CustomPhysicalProperties", PhysicalProperties.new(material))
		end
		Overrides.claim("FixLag", part, "Material", CONFIG.FixLag.SimplifiedMaterial)
	end
	if part:IsA("MeshPart") then
		Overrides.claim("FixLag", part, "RenderFidelity", Enum.RenderFidelity.Performance)
	end
end

local function reduceInstance(instance)
	local className = instance.ClassName
	if DISABLEABLE_CLASSES[className] then
		if not isProtected(instance, true) then
			Overrides.claim("FixLag", instance, "Enabled", false)
		end
	elseif className == "Atmosphere" then
		Overrides.claim("FixLag", instance, "Density", 0)
		Overrides.claim("FixLag", instance, "Haze", 0)
	elseif className == "Texture" then
		if not isProtected(instance, false) then
			Overrides.claim("FixLag", instance, "Transparency", 1)
		end
	elseif instance:IsA("BasePart") then
		simplifyPart(instance)
	end
end

local function scanForLag(session)
	local descendants = Workspace:GetDescendants() -- one-time scan, spread over many frames
	for index, instance in ipairs(descendants) do
		if not session.active then
			return
		end
		reduceInstance(instance)
		if index % CONFIG.FixLag.ScanBatchSize == 0 then
			RunService.Heartbeat:Wait()
		end
	end
	Notify.send("Fix Lag: initial scan finished", "info")
end

local function startFixLag(session)
	session.janitor:add(function()
		task.spawn(Overrides.releaseAll, "FixLag", CONFIG.FixLag.ScanBatchSize)
	end)
	Overrides.claim("FixLag", Lighting, "GlobalShadows", false)
	Overrides.claim("FixLag", Lighting, "FogEnd", CONFIG.FixLag.FogEnd)
	for _, descendant in ipairs(Lighting:GetDescendants()) do
		reduceInstance(descendant)
	end
	session.janitor:add(Workspace.DescendantAdded:Connect(reduceInstance)) -- effects added later
	session.janitor:add(Lighting.DescendantAdded:Connect(reduceInstance))
	session.janitor:add(task.spawn(scanForLag, session))
end

--------------------------------------------------------------------------------
-- FEATURE: FULL BRIGHT
--------------------------------------------------------------------------------
local function startFullBright(session)
	session.janitor:add(function()
		Overrides.releaseAll("FullBright")
	end)
	for property, value in pairs(CONFIG.FullBright) do
		Overrides.claim("FullBright", Lighting, property, value)
	end
end

--------------------------------------------------------------------------------
-- FEATURE: SPEED WALK
--------------------------------------------------------------------------------
local Speed = { value = CONFIG.WalkSpeed.Default, originals = setmetatable({}, { __mode = "k" }) }

local function applyWalkSpeed(humanoid)
	if Speed.originals[humanoid] == nil then
		Speed.originals[humanoid] = humanoid.WalkSpeed
	end
	humanoid.WalkSpeed = Speed.value
end

local function restoreWalkSpeed(humanoid)
	local original = Speed.originals[humanoid]
	Speed.originals[humanoid] = nil
	if humanoid.Parent then
		humanoid.WalkSpeed = original or CONFIG.WalkSpeed.Fallback
	end
end

local function checkSpeedOverride(humanoid)
	if humanoid.WalkSpeed ~= Speed.value then
		warnThrottled("speed", ("The game server changed WalkSpeed to %s (your setting is overridden)"):format(tostring(humanoid.WalkSpeed)))
	end
end

local function startSpeedWalk(session)
	perCharacter(session, function(humanoid, _root, scope)
		scope:add(function()
			restoreWalkSpeed(humanoid)
		end)
		applyWalkSpeed(humanoid)
		scope:add(humanoid:GetPropertyChangedSignal("WalkSpeed"):Connect(function()
			checkSpeedOverride(humanoid)
		end))
	end)
end

--------------------------------------------------------------------------------
-- FEATURE: HIGH JUMP
--------------------------------------------------------------------------------
local Jump = {
	values = { JumpPower = CONFIG.JumpPower.Default, JumpHeight = CONFIG.JumpHeight.Default },
	originals = setmetatable({}, { __mode = "k" }),
	modeChanged = newEvent(),
}

local function jumpPropertyOf(humanoid)
	if humanoid.UseJumpPower then
		return "JumpPower"
	end
	return "JumpHeight"
end

local function applyJump(humanoid)
	local property = jumpPropertyOf(humanoid)
	local record = Jump.originals[humanoid]
	if record and record.property ~= property then
		humanoid[record.property] = record.value -- the game switched jump mode
		record = nil
	end
	if not record then
		Jump.originals[humanoid] = { property = property, value = humanoid[property] }
	end
	humanoid[property] = Jump.values[property]
	Jump.modeChanged.fire(property)
end

local function restoreJump(humanoid)
	local record = Jump.originals[humanoid]
	Jump.originals[humanoid] = nil
	if record and humanoid.Parent then
		humanoid[record.property] = record.value
	end
end

local function startHighJump(session)
	perCharacter(session, function(humanoid, _root, scope)
		scope:add(function()
			restoreJump(humanoid)
		end)
		applyJump(humanoid)
		scope:add(humanoid:GetPropertyChangedSignal("UseJumpPower"):Connect(function()
			restoreJump(humanoid)
			applyJump(humanoid)
		end))
	end)
end

--------------------------------------------------------------------------------
-- FEATURE: NOCLIP (manual toggle)
--------------------------------------------------------------------------------
local function startManualNoclip(session)
	Noclip.request("Manual")
	session.janitor:add(function()
		Noclip.release("Manual")
	end)
end

--------------------------------------------------------------------------------
-- FEATURE: AUTO FARM
--------------------------------------------------------------------------------
local attackState = { last = 0 }

local function throttledAttack(enemy)
	local now = os.clock()
	if now - attackState.last < CONFIG.AttackInterval then
		return
	end
	attackState.last = now
	guarded("attackTarget", attackTarget, enemy)
end

local function enemyGoal(enemy)
	local targetPosition = enemy:GetPivot().Position
	local hoverPosition = targetPosition + Vector3.new(0, CONFIG.EnemyHoverDistance, 0)
	if CONFIG.FaceTargetPitch then
		return CFrame.lookAt(hoverPosition, targetPosition, Vector3.zAxis)
	end
	local flatTarget = Vector3.new(targetPosition.X, hoverPosition.Y, targetPosition.Z)
	if (flatTarget - hoverPosition).Magnitude < 0.5 then
		return CFrame.new(hoverPosition) * Character.root.CFrame.Rotation -- already above: keep heading
	end
	return CFrame.lookAt(hoverPosition, flatTarget)
end

local function farmEnemy(session, enemy)
	local function shouldStop()
		return getLivingHumanoid(enemy) == nil or enemy.Name ~= Selection.enemyType
	end
	followGoal(session, function()
		return enemyGoal(enemy)
	end, shouldStop, function()
		throttledAttack(enemy)
	end)
end

local function farmStep(session)
	local root = Character.getRoot()
	if not root then
		Status.set("AutoFarm", "Waiting for character")
		return false
	end
	local enemy = EnemyIndex.nearest(Selection.enemyType, root.Position)
	if not enemy then
		Status.set("AutoFarm", "Waiting for enemy to spawn")
		return false
	end
	Status.set("AutoFarm", "Farming " .. enemy.Name)
	farmEnemy(session, enemy)
	return true
end

local function runAutoLoop(session, context, step)
	while session.active do
		local ok, engaged = guarded(context, step, session)
		if not ok then
			task.wait(CONFIG.ErrorBackoff)
		elseif engaged then
			RunService.Heartbeat:Wait()
		else
			task.wait(CONFIG.SearchInterval)
		end
	end
end

local function startAutoFarm(session)
	Noclip.request("AutoFarm")
	session.janitor:add(function()
		Noclip.release("AutoFarm")
	end)
	session.janitor:add(function()
		cancelTween(session)
	end)
	session.janitor:add(task.spawn(runAutoLoop, session, "Auto Farm", farmStep))
end

--------------------------------------------------------------------------------
-- FEATURE: AUTO LOOT
--------------------------------------------------------------------------------
local function lootGoal(item)
	local root = Character.getRoot()
	if not root then
		return nil
	end
	local itemPosition = item:GetPivot().Position
	local offset = root.Position - itemPosition
	local flat = Vector3.new(offset.X, 0, offset.Z)
	local direction = Vector3.zAxis
	if flat.Magnitude > 0.1 then
		direction = flat.Unit
	end
	return CFrame.new(itemPosition + direction * CONFIG.LootStopDistance + Vector3.new(0, 2.5, 0))
end

local function runCollectLoot(item)
	local ok, result = guarded("collectLoot", collectLoot, item)
	if ok and result == false then
		warnThrottled("loot-hook", "collectLoot found no way to interact with " .. item.Name .. " - connect it to your loot system")
	end
end

local function collectItem(session, item)
	local arrivedAt = nil
	local function shouldStop()
		return not isLootValid(item) or (arrivedAt ~= nil and os.clock() - arrivedAt > CONFIG.LootCollectTimeout)
	end
	local function onArrive()
		if not arrivedAt then
			arrivedAt = os.clock()
			session.collectThread = task.spawn(runCollectLoot, item)
		end
	end
	followGoal(session, function()
		return lootGoal(item)
	end, shouldStop, onArrive)
	if isLootValid(item) then
		LootIndex.ignored[item] = os.clock() + CONFIG.LootIgnoreSeconds -- could not collect it, try others
	end
end

local function lootStep(session)
	local root = Character.getRoot()
	if not root then
		Status.set("AutoLoot", "Waiting for character")
		return false
	end
	local item = LootIndex.nearest(Selection.lootTags, root.Position)
	if not item then
		Status.set("AutoLoot", "Waiting for loot to spawn")
		return false
	end
	Status.set("AutoLoot", "Collecting " .. item.Name)
	collectItem(session, item)
	return true
end

local function startAutoLoot(session)
	Noclip.request("AutoLoot")
	session.janitor:add(function()
		Noclip.release("AutoLoot")
	end)
	session.janitor:add(function()
		cancelTween(session)
	end)
	session.janitor:add(function()
		local thread = session.collectThread
		if thread and coroutine.status(thread) ~= "dead" then
			task.cancel(thread)
		end
	end)
	session.janitor:add(task.spawn(runAutoLoop, session, "Auto Loot", lootStep))
end

--------------------------------------------------------------------------------
-- FEATURE: PLAYER ESP
--------------------------------------------------------------------------------
local ESP = { entries = {} }
local layoutCounters = setmetatable({}, { __mode = "k" })

local function create(className, properties, parent) -- builds an Instance, parents it last
	local instance = Instance.new(className)
	for key, value in pairs(properties) do
		instance[key] = value
	end
	if parent then
		if instance:IsA("GuiObject") and properties.LayoutOrder == nil then
			local order = (layoutCounters[parent] or 0) + 1
			layoutCounters[parent] = order
			instance.LayoutOrder = order
		end
		instance.Parent = parent
	end
	return instance
end

local function isSameTeam(other)
	return localPlayer.Team ~= nil and other.Team == localPlayer.Team
end

local function describeEntry(entry)
	local lines = {}
	if CONFIG.ESP.ShowNames then
		table.insert(lines, entry.player.Name)
	end
	local localRoot = Character.getRoot()
	if CONFIG.ESP.ShowDistance and localRoot then
		local distance = (localRoot.Position - entry.refs.target.Position).Magnitude
		table.insert(lines, ("%d studs"):format(math.floor(distance + 0.5)))
	end
	if CONFIG.ESP.ShowHealth then
		local humanoid = entry.refs.humanoid
		table.insert(lines, ("HP %d/%d"):format(math.floor(humanoid.Health + 0.5), math.floor(humanoid.MaxHealth + 0.5)))
	end
	return table.concat(lines, "  |  ")
end

local function refreshEntry(entry)
	local refs = entry.refs
	if not refs then
		return
	end
	local visible = refs.humanoid.Health > 0 and not (Settings.hideSameTeam and isSameTeam(entry.player))
	refs.highlight.Enabled = visible
	refs.billboard.Enabled = visible
	if not visible then
		return
	end
	local color = CONFIG.ESP.EnemyColor
	if isSameTeam(entry.player) then
		color = CONFIG.ESP.AllyColor
	end
	refs.highlight.FillColor = color
	refs.label.Text = describeEntry(entry)
	local ratio = math.clamp(refs.humanoid.Health / math.max(refs.humanoid.MaxHealth, 1), 0, 1)
	refs.fill.Size = UDim2.fromScale(ratio, 1)
	refs.fill.BackgroundColor3 = CONFIG.ESP.HealthLow:Lerp(CONFIG.ESP.HealthHigh, ratio)
	refs.bar.Visible = CONFIG.ESP.ShowHealth
end

local function buildBillboard(head)
	local billboard = create("BillboardGui", {
		Name = "UtilityMenuESP", Adornee = head, AlwaysOnTop = true, Size = UDim2.fromOffset(190, 34),
		StudsOffset = Vector3.new(0, 3, 0), LightInfluence = 0, MaxDistance = math.huge,
	}, head)
	local label = create("TextLabel", {
		Size = UDim2.new(1, 0, 0, 20), BackgroundTransparency = 1, TextColor3 = CONFIG.ESP.TextColor,
		TextStrokeTransparency = 0.4, Font = Enum.Font.GothamBold, TextSize = 12, Text = "",
	}, billboard)
	local bar = create("Frame", {
		Position = UDim2.new(0.15, 0, 0, 24), Size = UDim2.new(0.7, 0, 0, 5), BackgroundColor3 = Color3.fromRGB(20, 20, 20),
		BorderSizePixel = 0,
	}, billboard)
	local fill = create("Frame", { Size = UDim2.fromScale(1, 1), BorderSizePixel = 0 }, bar)
	return billboard, label, bar, fill
end

local function createVisuals(entry, character)
	local humanoid = character:WaitForChild("Humanoid", 10)
	local head = character:WaitForChild("Head", 10)
	if not humanoid or not head or entry.destroyed or entry.player.Character ~= character then
		return
	end
	entry.visuals:cleanup()
	local highlight = create("Highlight", {
		Name = "UtilityMenuESP", Adornee = character, FillTransparency = 0.75, OutlineColor = CONFIG.ESP.TextColor,
		DepthMode = Enum.HighlightDepthMode.AlwaysOnTop,
	}, character)
	local billboard, label, bar, fill = buildBillboard(head)
	entry.visuals:add(highlight)
	entry.visuals:add(billboard)
	entry.refs = { humanoid = humanoid, target = head, highlight = highlight, billboard = billboard, label = label, bar = bar, fill = fill }
	entry.visuals:add(humanoid.HealthChanged:Connect(function()
		refreshEntry(entry)
	end))
	refreshEntry(entry)
end

local function trackPlayer(other)
	if other == localPlayer or ESP.entries[other] then
		return
	end
	local entry = { player = other, janitor = Janitor.new(), visuals = Janitor.new(), destroyed = false }
	entry.janitor:add(entry.visuals)
	ESP.entries[other] = entry
	entry.janitor:add(other.CharacterAdded:Connect(function(character)
		task.spawn(guarded, "ESP", createVisuals, entry, character)
	end))
	entry.janitor:add(other.CharacterRemoving:Connect(function()
		entry.refs = nil
		entry.visuals:cleanup()
	end))
	entry.janitor:add(other:GetPropertyChangedSignal("Team"):Connect(function()
		refreshEntry(entry)
	end))
	if other.Character then
		task.spawn(guarded, "ESP", createVisuals, entry, other.Character)
	end
end

local function untrackPlayer(other)
	local entry = ESP.entries[other]
	if entry then
		ESP.entries[other] = nil
		entry.destroyed = true
		entry.janitor:cleanup()
	end
end

local function refreshAllESP()
	for _, entry in pairs(ESP.entries) do
		refreshEntry(entry)
	end
end

local function runESPLoop(session)
	while session.active do
		guarded("ESP", refreshAllESP)
		task.wait(CONFIG.ESP.UpdateInterval)
	end
end

local function startESP(session)
	session.janitor:add(function()
		for other in pairs(table.clone(ESP.entries)) do
			untrackPlayer(other)
		end
	end)
	for _, other in ipairs(Players:GetPlayers()) do
		trackPlayer(other)
	end
	session.janitor:add(Players.PlayerAdded:Connect(trackPlayer))
	session.janitor:add(Players.PlayerRemoving:Connect(untrackPlayer))
	session.janitor:add(localPlayer:GetPropertyChangedSignal("Team"):Connect(refreshAllESP))
	session.janitor:add(task.spawn(runESPLoop, session))
end

--------------------------------------------------------------------------------
-- FEATURE MANAGER (one shared place that starts, stops and cleans up everything)
--------------------------------------------------------------------------------
local Features = { sessions = {}, changed = newEvent(), defs = {}, order = {} }

local function addFeature(id, definition)
	Features.defs[id] = definition
	table.insert(Features.order, id)
end

addFeature("FixLag", { label = "Fix Lag", start = startFixLag })
addFeature("FullBright", { label = "Full Bright", start = startFullBright })
addFeature("SpeedWalk", { label = "Speed Walk", start = startSpeedWalk })
addFeature("HighJump", { label = "High Jump", start = startHighJump })
addFeature("AutoFarm", {
	label = "Auto Farm", start = startAutoFarm, exclusiveWith = { "AutoLoot" },
	validate = function()
		if not Selection.enemyType then
			return "Select an enemy type first"
		end
	end,
})
addFeature("AutoLoot", {
	label = "Auto Loot", start = startAutoLoot, exclusiveWith = { "AutoFarm" },
	validate = function()
		if next(Selection.lootTags) == nil then
			return "Select at least one loot type first"
		end
	end,
})
addFeature("Noclip", { label = "Noclip", start = startManualNoclip })
addFeature("PlayerESP", { label = "Player ESP", start = startESP })

function Features.isEnabled(id)
	return Features.sessions[id] ~= nil
end

function Features.stop(id)
	local session = Features.sessions[id]
	if not session then
		return
	end
	Features.sessions[id] = nil
	session.active = false
	session.janitor:cleanup()
	Status.set(id, "Off")
end

function Features.stopAll()
	for id in pairs(table.clone(Features.sessions)) do
		Features.stop(id)
	end
end

local function stopConflicts(id, definition)
	for _, otherId in ipairs(definition.exclusiveWith or {}) do
		if Features.isEnabled(otherId) then
			Features.stop(otherId)
			Features.changed.fire(otherId, false)
			Notify.send(("%s turned off: %s controls movement"):format(Features.defs[otherId].label, definition.label), "warning")
		end
	end
end

local function startFeature(id, definition)
	local session = { id = id, active = true, janitor = Janitor.new() }
	Features.sessions[id] = session
	local ok, err = pcall(definition.start, session)
	if not ok then
		reportError(definition.label, err)
		Features.stop(id)
		return false
	end
	return true
end

function Features.setEnabled(id, wanted)
	local definition = Features.defs[id]
	if wanted == Features.isEnabled(id) then
		return
	end
	if not wanted then
		Features.stop(id)
		Notify.send(definition.label .. " disabled", "info")
	else
		local problem = definition.validate and definition.validate()
		if problem then
			Notify.send(problem, "error")
		else
			stopConflicts(id, definition)
			Status.set(id, "Starting")
			if startFeature(id, definition) then
				Notify.send(definition.label .. " enabled", "success")
			end
		end
	end
	Features.changed.fire(id, Features.isEnabled(id))
end

--------------------------------------------------------------------------------
-- UI HELPERS
--------------------------------------------------------------------------------
local activeDrags = {}

local function isPointerPress(input)
	return input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch
end

-- Follows a mouse/touch drag until release. Returns a function that stops it.
local function trackPointer(input, onMove)
	local scope = Janitor.new()
	activeDrags[scope] = true
	local function finish()
		activeDrags[scope] = nil
		scope:cleanup()
	end
	scope:add(UserInputService.InputChanged:Connect(function(changed)
		if changed.UserInputType == Enum.UserInputType.MouseMovement or changed == input then
			onMove(changed.Position)
		end
	end))
	scope:add(UserInputService.InputEnded:Connect(function(ended)
		local mouseRelease = ended.UserInputType == Enum.UserInputType.MouseButton1
			and input.UserInputType == Enum.UserInputType.MouseButton1
		if ended == input or mouseRelease then
			finish()
		end
	end))
	return finish
end

local function createText(className, parent, text, properties)
	local base = {
		Text = text, BackgroundTransparency = 1, TextColor3 = T.Text, Font = Enum.Font.GothamMedium,
		TextSize = 13, TextXAlignment = Enum.TextXAlignment.Left,
	}
	for key, value in pairs(properties or {}) do
		base[key] = value
	end
	return create(className, base, parent)
end

local function rounded(instance, radius)
	create("UICorner", { CornerRadius = UDim.new(0, radius or 6) }, instance)
end

local function formatNumber(value)
	if value % 1 == 0 then
		return tostring(value)
	end
	return ("%.1f"):format(value)
end

local function createCard(parent)
	local card = create("Frame", {
		Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundColor3 = T.Panel, BorderSizePixel = 0,
	}, parent)
	rounded(card)
	create("UIPadding", {
		PaddingTop = UDim.new(0, 6), PaddingBottom = UDim.new(0, 6), PaddingLeft = UDim.new(0, 8), PaddingRight = UDim.new(0, 8),
	}, card)
	create("UIListLayout", { Padding = UDim.new(0, 6), SortOrder = Enum.SortOrder.LayoutOrder }, card)
	return card
end

local function createSwitch(parent, label, name, onActivated)
	local row = create("Frame", { Size = UDim2.new(1, 0, 0, 26), BackgroundTransparency = 1 }, parent)
	createText("TextLabel", row, label, { Size = UDim2.new(1, -56, 1, 0), TextSize = 14 })
	local button = createText("TextButton", row, "OFF", {
		Name = name, AnchorPoint = Vector2.new(1, 0.5), Position = UDim2.new(1, 0, 0.5, 0), Size = UDim2.fromOffset(50, 22),
		BackgroundTransparency = 0, TextXAlignment = Enum.TextXAlignment.Center, TextSize = 12, AutoButtonColor = true,
	})
	rounded(button, 11)
	local function setState(isOn)
		button.Text = isOn and "ON" or "OFF"
		button.BackgroundColor3 = isOn and T.On or T.Off
	end
	setState(false)
	button.Activated:Connect(onActivated)
	return setState
end

local function createSliderRow(parent, label, step, name, onCommit)
	local row = create("Frame", { Size = UDim2.new(1, 0, 0, 44), BackgroundTransparency = 1 }, parent)
	createText("TextLabel", row, label, { Size = UDim2.new(1, -70, 0, 20) })
	local box = createText("TextBox", row, "", {
		Name = name, AnchorPoint = Vector2.new(1, 0), Position = UDim2.new(1, 0, 0, 0), Size = UDim2.fromOffset(64, 20),
		BackgroundTransparency = 0, BackgroundColor3 = T.Off, ClearTextOnFocus = false, TextXAlignment = Enum.TextXAlignment.Center,
	})
	rounded(box, 4)
	local track = create("Frame", { Name = name .. "_Track", Position = UDim2.new(0, 0, 0, 30), Size = UDim2.new(1, 0, 0, 8), BackgroundColor3 = T.Off, BorderSizePixel = 0 }, row)
	rounded(track, 4)
	local fill = create("Frame", { Size = UDim2.fromScale(0, 1), BackgroundColor3 = T.Accent, BorderSizePixel = 0 }, track)
	rounded(fill, 4)
	local state = { min = 0, max = 1, value = 0 }
	local function render()
		fill.Size = UDim2.fromScale(math.clamp((state.value - state.min) / math.max(state.max - state.min, 1e-6), 0, 1), 1)
		box.Text = formatNumber(state.value)
	end
	local function commit(value)
		state.value = math.clamp(math.floor(value / step + 0.5) * step, state.min, state.max)
		render()
		onCommit(state.value)
	end
	track.InputBegan:Connect(function(input)
		if isPointerPress(input) then
			local function moveTo(position)
				local alpha = math.clamp((position.X - track.AbsolutePosition.X) / math.max(track.AbsoluteSize.X, 1), 0, 1)
				commit(state.min + alpha * (state.max - state.min))
			end
			moveTo(input.Position)
			trackPointer(input, moveTo)
		end
	end)
	box.FocusLost:Connect(function()
		local number = tonumber(box.Text)
		if not number or number ~= number or math.abs(number) == math.huge then
			Notify.send("Enter a valid number", "error")
			render()
		elseif number < state.min or number > state.max then
			Notify.send(("Value must be between %s and %s"):format(formatNumber(state.min), formatNumber(state.max)), "error")
			render()
		else
			commit(number)
		end
	end)
	return {
		setRange = function(min, max)
			state.min, state.max = min, max
			state.value = math.clamp(state.value, min, max)
			render()
		end,
		setValue = function(value)
			state.value = math.clamp(value, state.min, state.max)
			render()
		end,
	}
end

local function createDropdown(parent, settings)
	local selected = {}
	local container = create("Frame", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1 }, parent)
	create("UIListLayout", { Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }, container)
	local header = createText("TextButton", container, settings.placeholder, {
		Name = "Dropdown_" .. settings.name, Size = UDim2.new(1, 0, 0, 26), BackgroundTransparency = 0, BackgroundColor3 = T.Off,
		TextTruncate = Enum.TextTruncate.AtEnd,
	})
	rounded(header, 4)
	local panel = create("Frame", { Visible = false, Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1 }, container)
	create("UIListLayout", { Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }, panel)
	local search = createText("TextBox", panel, "", {
		Name = "Search_" .. settings.name, PlaceholderText = "Search...", Size = UDim2.new(1, 0, 0, 24), BackgroundTransparency = 0,
		BackgroundColor3 = T.Background, ClearTextOnFocus = false,
	})
	rounded(search, 4)
	local list = create("ScrollingFrame", {
		Size = UDim2.new(1, 0, 0, 96), BackgroundTransparency = 1, BorderSizePixel = 0, ScrollBarThickness = 3,
		CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.Y,
	}, panel)
	create("UIListLayout", { Padding = UDim.new(0, 2), SortOrder = Enum.SortOrder.LayoutOrder }, list)

	local function updateHeader()
		local names = {}
		for name in pairs(selected) do
			table.insert(names, name)
		end
		table.sort(names)
		header.Text = #names == 0 and settings.placeholder or table.concat(names, ", ")
	end
	local function choose(name)
		if settings.multi then
			selected[name] = (not selected[name]) or nil
		else
			selected = { [name] = true }
			panel.Visible = false
		end
		updateHeader()
		settings.onChanged(selected)
	end
	local function rebuild()
		for _, child in ipairs(list:GetChildren()) do
			if child:IsA("TextButton") then
				child:Destroy()
			end
		end
		local filter = string.lower(search.Text)
		for _, name in ipairs(settings.getOptions()) do
			if filter == "" or string.find(string.lower(name), filter, 1, true) then
				local button = createText("TextButton", list, name, {
					Name = "Option_" .. name, Size = UDim2.new(1, -4, 0, 22), BackgroundTransparency = 0,
					BackgroundColor3 = selected[name] and T.Accent or T.Background,
				})
				button.Activated:Connect(function()
					choose(name)
					if panel.Visible then
						rebuild()
					end
				end)
			end
		end
	end
	search:GetPropertyChangedSignal("Text"):Connect(rebuild)
	header.Activated:Connect(function()
		panel.Visible = not panel.Visible
		if panel.Visible then
			rebuild()
		end
	end)
	return {
		refresh = function()
			if panel.Visible then
				rebuild()
			end
		end,
	}
end

--------------------------------------------------------------------------------
-- UI: notifications, window, feature cards
--------------------------------------------------------------------------------
local function createNotifier(gui)
	local holder = create("Frame", {
		Name = "Notifications", AnchorPoint = Vector2.new(0.5, 1), Position = UDim2.new(0.5, 0, 1, -24), Size = UDim2.fromOffset(320, 0),
		AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1,
	}, gui)
	create("UIListLayout", {
		Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder, VerticalAlignment = Enum.VerticalAlignment.Bottom,
		HorizontalAlignment = Enum.HorizontalAlignment.Center,
	}, holder)
	local colors = { success = T.Success, error = T.Error, warning = T.Warning, info = T.Info }
	return function(text, kind)
		local toasts = {}
		for _, child in ipairs(holder:GetChildren()) do
			if child:IsA("TextLabel") then
				table.insert(toasts, child)
			end
		end
		if #toasts >= CONFIG.MaxNotifications then
			toasts[1]:Destroy()
		end
		local toast = createText("TextLabel", holder, text, {
			Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 0.1,
			BackgroundColor3 = colors[kind or "info"] or T.Info, TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Center,
		})
		rounded(toast, 6)
		create("UIPadding", { PaddingTop = UDim.new(0, 5), PaddingBottom = UDim.new(0, 5), PaddingLeft = UDim.new(0, 8), PaddingRight = UDim.new(0, 8) }, toast)
		Debris:AddItem(toast, CONFIG.NotificationSeconds)
	end
end

local function createWindow(gui)
	local menu = create("Frame", {
		Name = "Menu", Position = UDim2.fromOffset(16, 80), Size = UDim2.fromOffset(CONFIG.MenuWidth, 300),
		BackgroundColor3 = T.Background, BorderSizePixel = 0, ClipsDescendants = true,
	}, gui)
	rounded(menu, 8)
	local titleBar = create("Frame", { Name = "TitleBar", Size = UDim2.new(1, 0, 0, 30), BackgroundColor3 = T.Panel, BorderSizePixel = 0 }, menu)
	createText("TextLabel", titleBar, CONFIG.MenuTitle, { Position = UDim2.fromOffset(10, 0), Size = UDim2.new(1, -70, 1, 0), Font = Enum.Font.GothamBold, TextSize = 14 })
	local function titleButton(name, text, offset)
		local button = createText("TextButton", titleBar, text, {
			Name = name, AnchorPoint = Vector2.new(1, 0.5), Position = UDim2.new(1, offset, 0.5, 0), Size = UDim2.fromOffset(24, 22),
			BackgroundTransparency = 0, BackgroundColor3 = T.Off, TextXAlignment = Enum.TextXAlignment.Center, TextSize = 14,
		})
		rounded(button, 4)
		return button
	end
	local close = titleButton("CloseButton", "\u{00D7}", -6)
	local minimize = titleButton("MinimizeButton", "\u{2013}", -36)
	local body = create("ScrollingFrame", {
		Name = "Body", Position = UDim2.fromOffset(0, 30), Size = UDim2.new(1, 0, 1, -30), BackgroundTransparency = 1, BorderSizePixel = 0,
		ScrollBarThickness = 4, CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.Y,
	}, menu)
	create("UIPadding", { PaddingTop = UDim.new(0, 8), PaddingBottom = UDim.new(0, 8), PaddingLeft = UDim.new(0, 8), PaddingRight = UDim.new(0, 12) }, body)
	create("UIListLayout", { Padding = UDim.new(0, 8), SortOrder = Enum.SortOrder.LayoutOrder }, body)
	return { menu = menu, titleBar = titleBar, close = close, minimize = minimize, body = body }
end

local function bindWindowBehavior(gui, window)
	local menu = window.menu
	local state = { visible = true, minimized = false }
	local openButton = createText("TextButton", gui, "Menu", {
		Name = "OpenButton", AnchorPoint = Vector2.new(1, 0.5), Position = UDim2.new(1, -8, 0.4, 0), Size = UDim2.fromOffset(52, 28),
		BackgroundTransparency = 0.2, BackgroundColor3 = T.Panel, TextXAlignment = Enum.TextXAlignment.Center,
	})
	rounded(openButton, 6)
	local function clampPosition(position)
		local maxX = math.max(gui.AbsoluteSize.X - menu.AbsoluteSize.X, 0)
		local maxY = math.max(gui.AbsoluteSize.Y - menu.AbsoluteSize.Y, 0)
		return Vector2.new(math.clamp(position.X, 0, maxX), math.clamp(position.Y, 0, maxY))
	end
	local function applyLayout()
		local height = math.clamp(gui.AbsoluteSize.Y * 0.7, 200, CONFIG.MenuMaxHeight)
		menu.Size = UDim2.fromOffset(CONFIG.MenuWidth, state.minimized and 30 or height)
		menu.Visible = state.visible
		window.body.Visible = not state.minimized
		local position = clampPosition(Vector2.new(menu.Position.X.Offset, menu.Position.Y.Offset))
		menu.Position = UDim2.fromOffset(position.X, position.Y)
	end
	window.titleBar.InputBegan:Connect(function(input)
		if isPointerPress(input) then
			local startPointer = input.Position
			local startOffset = Vector2.new(menu.Position.X.Offset, menu.Position.Y.Offset)
			trackPointer(input, function(position)
				local target = clampPosition(startOffset + Vector2.new(position.X - startPointer.X, position.Y - startPointer.Y))
				menu.Position = UDim2.fromOffset(target.X, target.Y)
			end)
		end
	end)
	window.minimize.Activated:Connect(function()
		state.minimized = not state.minimized
		applyLayout()
	end)
	window.close.Activated:Connect(function()
		state.visible = false
		applyLayout()
		Notify.send(("Menu hidden - press %s or tap Menu to reopen"):format(CONFIG.MenuToggleKey.Name), "info")
	end)
	local function toggleVisible()
		state.visible = not state.visible
		applyLayout()
	end
	openButton.Activated:Connect(toggleVisible)
	rootJanitor:add(UserInputService.InputBegan:Connect(function(input, processed)
		if not processed and input.KeyCode == CONFIG.MenuToggleKey then
			toggleVisible()
		end
	end))
	rootJanitor:add(gui:GetPropertyChangedSignal("AbsoluteSize"):Connect(applyLayout))
	rootJanitor:add(function()
		for scope in pairs(table.clone(activeDrags)) do
			activeDrags[scope] = nil
			scope:cleanup()
		end
	end)
	applyLayout()
end

local function createFeatureCard(parent, id)
	local definition = Features.defs[id]
	local card = createCard(parent)
	local setState = createSwitch(card, definition.label, "Toggle_" .. id, function()
		Features.setEnabled(id, not Features.isEnabled(id))
	end)
	Features.changed.connect(function(changedId, enabled)
		if changedId == id then
			setState(enabled)
		end
	end)
	return card
end

local function createStatusLabel(card, id)
	local label = createText("TextLabel", card, "Status: Off", { Name = "Status_" .. id, Size = UDim2.new(1, 0, 0, 16), TextColor3 = T.Muted, TextSize = 12 })
	Status.changed.connect(function(changedId, text)
		if changedId == id then
			label.Text = "Status: " .. text
		end
	end)
end

local function addSpeedControls(card)
	local slider = createSliderRow(card, "Walk speed", 1, "Input_WalkSpeed", function(value)
		Speed.value = value
		local humanoid = Character.humanoid
		if Features.isEnabled("SpeedWalk") and humanoid then
			applyWalkSpeed(humanoid)
		end
	end)
	slider.setRange(CONFIG.WalkSpeed.Min, CONFIG.WalkSpeed.Max)
	slider.setValue(Speed.value)
end

local function addJumpControls(card)
	local currentProperty = "JumpPower"
	local slider
	local function useMode(property)
		currentProperty = property
		local range = CONFIG[property]
		slider.setRange(range.Min, range.Max)
		slider.setValue(Jump.values[property])
	end
	slider = createSliderRow(card, "Jump", 0.5, "Input_Jump", function(value)
		Jump.values[currentProperty] = value
		local humanoid = Character.humanoid
		if Features.isEnabled("HighJump") and humanoid then
			applyJump(humanoid)
		end
	end)
	Jump.modeChanged.connect(useMode)
	useMode(Character.humanoid and jumpPropertyOf(Character.humanoid) or "JumpPower")
end

local function addFarmControls(card)
	local dropdown = createDropdown(card, {
		name = "AutoFarm", placeholder = "Select enemy type", multi = false, getOptions = EnemyIndex.typeNames,
		onChanged = function(selected)
			Selection.enemyType = next(selected)
		end,
	})
	EnemyIndex.changed.connect(dropdown.refresh)
	createStatusLabel(card, "AutoFarm")
end

local function addLootControls(card)
	createDropdown(card, {
		name = "AutoLoot", placeholder = "Select loot types", multi = true, getOptions = function()
			return CONFIG.LootTags
		end,
		onChanged = function(selected)
			Selection.lootTags = table.clone(selected)
		end,
	})
	createStatusLabel(card, "AutoLoot")
end

local function addESPControls(card)
	local setState
	setState = createSwitch(card, "Opposing teams only", "Toggle_HideSameTeam", function()
		Settings.hideSameTeam = not Settings.hideSameTeam
		setState(Settings.hideSameTeam)
		refreshAllESP()
	end)
	setState(Settings.hideSameTeam)
end

local FEATURE_EXTRAS = {
	SpeedWalk = addSpeedControls, HighJump = addJumpControls, AutoFarm = addFarmControls,
	AutoLoot = addLootControls, PlayerESP = addESPControls,
}

local function buildMenu(gui)
	Notify.send = createNotifier(gui)
	local window = createWindow(gui)
	for _, id in ipairs(Features.order) do
		local card = createFeatureCard(window.body, id)
		local extras = FEATURE_EXTRAS[id]
		if extras then
			extras(card)
		end
	end
	bindWindowBehavior(gui, window)
end

--------------------------------------------------------------------------------
-- STARTUP / SHUTDOWN
--------------------------------------------------------------------------------
local isShutDown = false

local function shutdown()
	if isShutDown then
		return
	end
	isShutDown = true
	Features.stopAll()
	rootJanitor:cleanup()
end

local function main()
	local previous = playerGui:FindFirstChild(CONFIG.GuiName)
	if previous then
		previous:Destroy() -- the older copy shuts itself down when its gui is destroyed
	end
	local gui = create("ScreenGui", {
		Name = CONFIG.GuiName, ResetOnSpawn = false, IgnoreGuiInset = true, DisplayOrder = 100, ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
	})
	rootJanitor:add(gui)
	rootJanitor:add(gui.Destroying:Connect(shutdown))
	startCharacterTracking()
	EnemyIndex.start()
	LootIndex.start()
	buildMenu(gui)
	gui.Parent = playerGui
end

main()
