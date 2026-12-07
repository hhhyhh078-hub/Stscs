-- Check for table that is shared between executions.
if not shared then
	return warn("No shared, no script.")
end

-- Constants.
local CONFIG_FILE = "InvisibilityConfig.json"
local MENU_KEY = Enum.KeyCode.RightShift
local VOID_POSITIONS = {
	Vector3.new(-25.95, 84, 3537.55),
	Vector3.new(-25.95, 84, -3537.55),
	Vector3.new(3537.55, 84, -25.95),
}
local VOID_CLEARANCE = 30
local MIN_SETTLE_TIME = 0.15
local MAX_SETTLE_TIME = 0.8
local RESPAWN_DELAY = 0.5
local WINDOW_WIDTH = 300
local WINDOW_HEIGHT = 300
local TITLE_HEIGHT = 34
local THEME = {
	background = Color3.fromRGB(16, 16, 22),
	surface = Color3.fromRGB(27, 27, 36),
	track = Color3.fromRGB(52, 52, 66),
	accent = Color3.fromRGB(124, 92, 255),
	text = Color3.fromRGB(236, 236, 246),
	subtext = Color3.fromRGB(135, 135, 158),
	good = Color3.fromRGB(80, 200, 120),
	warning = Color3.fromRGB(240, 190, 70),
	white = Color3.fromRGB(255, 255, 255),
}
local STATE_STYLES = {
	visible = { text = "Visible", detail = "Everyone can see you", color = THEME.subtext },
	hiding = { text = "Hiding...", detail = "Parking your server position", color = THEME.warning },
	hidden = { text = "Hidden", detail = "Others cannot see you", color = THEME.good },
	exposed = { text = "Resynced", detail = "Server sees your real position", color = THEME.warning },
}

-- Services.
local playersService = game:GetService("Players")
local userInputService = game:GetService("UserInputService")
local tweenService = game:GetService("TweenService")
local starterGui = game:GetService("StarterGui")
local httpService = game:GetService("HttpService")
local coreGui = game:GetService("CoreGui")

local localPlayer = playersService.LocalPlayer

---@class Maid
local Maid = {}
Maid.__index = Maid

---Create a new Maid.
---@return Maid
function Maid.new()
	return setmetatable({ items = {} }, Maid)
end

---Track a connection, instance or function for cleanup.
---@param item any
---@return any
function Maid:add(item)
	table.insert(self.items, item)
	return item
end

---Clean up everything that is tracked.
function Maid:clean()
	local items = self.items
	self.items = {}

	for _, item in items do
		local itemType = typeof(item)

		if itemType == "RBXScriptConnection" then
			item:Disconnect()
		elseif itemType == "Instance" then
			item:Destroy()
		elseif itemType == "function" then
			item()
		end
	end
end

---@class Signal
local Signal = {}
Signal.__index = Signal

---Create a new Signal.
---@return Signal
function Signal.new()
	return setmetatable({ callbacks = {} }, Signal)
end

---Connect a callback to the signal.
---@param callback function
function Signal:connect(callback)
	table.insert(self.callbacks, callback)
end

---Fire every connected callback.
---@param ... any
function Signal:fire(...)
	for _, callback in self.callbacks do
		task.spawn(callback, ...)
	end
end

---Remove every connected callback.
function Signal:clear()
	self.callbacks = {}
end

local Config = {
	values = {
		toggleKey = "V",
		revealKey = "B",
		ghost = true,
		ghostTransparency = 0.5,
		notifications = true,
	},
}

---Load the saved settings if the executor supports files.
function Config.load()
	if typeof(isfile) ~= "function" or typeof(readfile) ~= "function" then
		return
	end

	local success, saved = pcall(function()
		if isfile(CONFIG_FILE) then
			return httpService:JSONDecode(readfile(CONFIG_FILE))
		end
	end)

	if not success or typeof(saved) ~= "table" then
		return
	end

	-- Only accept values that match the type of the defaults.
	for key, default in Config.values do
		if typeof(saved[key]) == typeof(default) then
			Config.values[key] = saved[key]
		end
	end
end

---Save the settings if the executor supports files.
function Config.save()
	if typeof(writefile) ~= "function" then
		return
	end

	pcall(function()
		writefile(CONFIG_FILE, httpService:JSONEncode(Config.values))
	end)
end

---Get a key code from its saved name.
---@param name string
---@param fallback Enum.KeyCode
---@return Enum.KeyCode
function Config.getKey(name, fallback)
	local success, keyCode = pcall(function()
		return Enum.KeyCode[name]
	end)

	return success and keyCode or fallback
end

local Invisibility = {
	wanted = false,
	active = false,
	busy = false,
	revealing = false,
	state = "visible",
	seat = nil,
	keys = {},
	maid = Maid.new(),
	stateChanged = Signal.new(),
}

local Interface = { gui = nil, listening = false }

---Show a notification when they are enabled in the settings.
---@param text string
local function notify(text)
	if not Config.values.notifications then
		return
	end

	pcall(function()
		starterGui:SetCore("SendNotification", { Title = "Invisibility", Text = text, Duration = 3 })
	end)
end

---Get the current ping in seconds.
---@return number
local function getPing()
	local success, ping = pcall(localPlayer.GetNetworkPing, localPlayer)
	return success and ping or 0
end

---Get the torso part for R6 and R15 rigs.
---@param character Model
---@return BasePart?
local function getTorso(character)
	return character:FindFirstChild("UpperTorso") or character:FindFirstChild("Torso")
end

---Get the local-only transparency used while hidden.
---@return number
local function getGhostTransparency()
	if not Config.values.ghost then
		return 0
	end

	return Config.values.ghostTransparency
end

---Set the local-only transparency so you can still see yourself.
---@param character Model
---@param transparency number
local function setGhost(character, transparency)
	for _, instance in character:GetDescendants() do
		if instance:IsA("BasePart") then
			instance.LocalTransparencyModifier = transparency
		end
	end
end

---Destroy the active seat.
local function clearSeat()
	local seat = Invisibility.seat
	if not seat then
		return
	end

	Invisibility.seat = nil
	seat:Destroy()
end

---Pick the first parking spot that is not inside map geometry.
---@return Vector3
local function findVoidPosition()
	local params = OverlapParams.new()
	params.MaxParts = 1

	for _, position in VOID_POSITIONS do
		local clear = #workspace:GetPartBoundsInRadius(position, VOID_CLEARANCE, params) == 0
		if clear and position.Y > workspace.FallenPartsDestroyHeight + 50 then
			return position
		end
	end

	return VOID_POSITIONS[1]
end

---Park the character far away, attach an unreplicated seat, then return home.
---@param character Model
---@param rootPart BasePart
---@param torso BasePart
---@return Seat?
local function park(character, rootPart, torso)
	local returnCFrame = rootPart.CFrame

	-- Wait long enough for the server to receive the parked position.
	rootPart.CFrame = CFrame.new(findVoidPosition())
	task.wait(math.min(getPing() + MIN_SETTLE_TIME, MAX_SETTLE_TIME))

	-- Abort if the character changed while we were away.
	if localPlayer.Character ~= character or not rootPart:IsDescendantOf(workspace) then
		return nil
	end

	local seat = Instance.new("Seat")
	seat.Name = httpService:GenerateGUID(false)
	seat.Transparency = 1
	seat.Anchored = false
	seat.CanCollide = false
	seat.CanQuery = false
	seat.CFrame = rootPart.CFrame
	seat.Parent = workspace

	-- Keep the torso offset so the character does not snap on weld.
	local weld = Instance.new("Weld")
	weld.Part0 = seat
	weld.Part1 = torso
	weld.C0 = seat.CFrame:ToObjectSpace(torso.CFrame)
	weld.Parent = seat

	task.wait()

	-- The seat only exists locally, so the server stays parked while we return.
	seat.CFrame = returnCFrame
	rootPart.AssemblyLinearVelocity = Vector3.zero
	rootPart.AssemblyAngularVelocity = Vector3.zero

	return seat
end

---Change the current state and notify listeners.
---@param state string
function Invisibility.setState(state)
	Invisibility.state = state
	Invisibility.stateChanged:fire(state)
end

---Hide the character from the server and other players.
function Invisibility.apply()
	if Invisibility.busy or Invisibility.active then
		return
	end

	local character = localPlayer.Character
	local rootPart = character and character:FindFirstChild("HumanoidRootPart")
	local torso = character and getTorso(character)
	if not rootPart or not torso then
		notify("Character is not ready.")
		return Invisibility.setState(Invisibility.wanted and "exposed" or "visible")
	end

	local camera = workspace.CurrentCamera
	local cameraType = camera.CameraType

	Invisibility.busy = true
	Invisibility.setState("hiding")

	-- Hold the camera still so the trip is not visible.
	camera.CameraType = Enum.CameraType.Scriptable
	local success, result = pcall(park, character, rootPart, torso)
	camera.CameraType = cameraType

	Invisibility.busy = false

	if not success then
		warn(result)
	end

	if not success or not result then
		return Invisibility.setState(Invisibility.wanted and "exposed" or "visible")
	end

	local seat = result
	Invisibility.seat = seat
	Invisibility.active = true

	-- It was turned off while we were busy.
	if not Invisibility.wanted then
		return Invisibility.release()
	end

	setGhost(character, getGhostTransparency())
	Invisibility.setState("hidden")

	-- Something else removed the seat, so we are visible again.
	seat.AncestryChanged:Connect(function()
		if seat.Parent or Invisibility.seat ~= seat then
			return
		end

		Invisibility.seat = nil
		Invisibility.active = false
		Invisibility.wanted = false
		Invisibility.setState("visible")
		notify("Seat was removed, invisibility is off.")
	end)
end

---Make the character visible to the server again.
function Invisibility.release()
	Invisibility.active = false
	clearSeat()

	local character = localPlayer.Character
	if character then
		setGhost(character, 0)
	end

	-- A trip is in progress, so it reports its own state when it ends.
	if Invisibility.busy then
		return
	end

	Invisibility.setState(Invisibility.wanted and "exposed" or "visible")
end

---Apply the ghost settings to the current character.
function Invisibility.refreshGhost()
	local character = localPlayer.Character
	if character and Invisibility.active then
		setGhost(character, getGhostTransparency())
	end
end

---Turn invisibility on.
function Invisibility.enable()
	Invisibility.wanted = true
	Invisibility.apply()
end

---Turn invisibility off.
function Invisibility.disable()
	Invisibility.wanted = false
	Invisibility.release()
end

---Toggle invisibility.
function Invisibility.toggle()
	if Invisibility.wanted then
		return Invisibility.disable()
	end

	Invisibility.enable()
end

---Temporarily show the server where you really are, for interactions.
function Invisibility.reveal()
	if not Invisibility.active then
		return
	end

	Invisibility.revealing = true
	Invisibility.release()
end

---Hide again after a reveal.
function Invisibility.conceal()
	if not Invisibility.revealing then
		return
	end

	Invisibility.revealing = false

	if Invisibility.wanted then
		Invisibility.apply()
	end
end

---Park the character again, for example after a server-side teleport.
function Invisibility.refresh()
	if not Invisibility.wanted or Invisibility.busy then
		return
	end

	Invisibility.release()
	Invisibility.apply()
end

---Re-apply invisibility after the character respawns.
---@param character Model
local function onCharacterAdded(character)
	clearSeat()
	Invisibility.active = false
	Invisibility.revealing = false

	local humanoid = character:WaitForChild("Humanoid")
	humanoid.Died:Connect(Invisibility.release)

	if not Invisibility.wanted then
		return Invisibility.setState("visible")
	end

	Invisibility.setState("hiding")
	character:WaitForChild("HumanoidRootPart")
	task.wait(RESPAWN_DELAY)

	-- Let any aborted attempt finish first.
	while Invisibility.busy do
		task.wait()
	end

	Invisibility.apply()
end

---Check whether an input is a click or a touch.
---@param input InputObject
---@return boolean
local function isPress(input)
	return input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch
end

---Create an instance, apply the properties and parent it last.
---@param className string
---@param properties table
---@return Instance
local function create(className, properties)
	local instance = Instance.new(className)
	local parent = properties.Parent
	properties.Parent = nil

	if instance:IsA("GuiObject") then
		instance.BorderSizePixel = 0
	end

	for name, value in properties do
		instance[name] = value
	end

	instance.Parent = parent
	return instance
end

---Create a label with the default look.
---@param parent Instance
---@param text string
---@param properties table
---@return TextLabel
local function createLabel(parent, text, properties)
	properties.Parent = parent
	properties.Text = text
	properties.BackgroundTransparency = 1
	properties.Font = properties.Font or Enum.Font.Gotham
	properties.TextColor3 = properties.TextColor3 or THEME.text
	properties.TextSize = properties.TextSize or 13
	properties.TextXAlignment = properties.TextXAlignment or Enum.TextXAlignment.Left

	return create("TextLabel", properties)
end

---Round the corners of an instance.
---@param instance Instance
---@param radius number
local function addCorner(instance, radius)
	create("UICorner", { Parent = instance, CornerRadius = UDim.new(0, radius) })
end

---Create a full width button.
---@param parent Instance
---@param text string
---@param height number
---@return TextButton
local function createButton(parent, text, height)
	local button = create("TextButton", {
		Parent = parent,
		AutoButtonColor = false,
		BackgroundColor3 = THEME.surface,
		Font = Enum.Font.GothamMedium,
		Size = UDim2.new(1, 0, 0, height),
		Text = text,
		TextColor3 = THEME.text,
		TextSize = 13,
	})

	addCorner(button, 8)
	return button
end

---Tween properties on an instance.
---@param instance Instance
---@param goals table
local function tween(instance, goals)
	tweenService:Create(instance, TweenInfo.new(0.15, Enum.EasingStyle.Quad), goals):Play()
end

---@class Switch
local Switch = {}
Switch.__index = Switch

---Create a new Switch.
---@param parent Instance
---@param text string
---@param value boolean
---@param callback function
---@return Switch
function Switch.new(parent, text, value, callback)
	local self = setmetatable({}, Switch)
	self.value = value
	self.callback = callback

	local row = create("Frame", {
		Parent = parent,
		BackgroundColor3 = THEME.surface,
		Size = UDim2.new(1, 0, 0, 32),
	})
	addCorner(row, 8)

	createLabel(row, text, {
		Position = UDim2.fromOffset(10, 0),
		Size = UDim2.new(1, -60, 1, 0),
	})

	self.track = create("TextButton", {
		Parent = row,
		AnchorPoint = Vector2.new(1, 0.5),
		AutoButtonColor = false,
		Position = UDim2.new(1, -10, 0.5, 0),
		Size = UDim2.fromOffset(38, 20),
		Text = "",
	})
	addCorner(self.track, 10)

	self.knob = create("Frame", {
		Parent = self.track,
		AnchorPoint = Vector2.new(0, 0.5),
		BackgroundColor3 = THEME.white,
		Size = UDim2.fromOffset(14, 14),
	})
	addCorner(self.knob, 7)

	self.track.Activated:Connect(function()
		self:set(not self.value)
		self.callback(self.value)
	end)

	self:render(false)
	return self
end

---Set the value of the switch.
---@param value boolean
function Switch:set(value)
	self.value = value
	self:render(true)
end

---Update the visuals of the switch.
---@param animate boolean
function Switch:render(animate)
	local trackColor = self.value and THEME.accent or THEME.track
	local knobPosition = self.value and UDim2.new(1, -17, 0.5, 0) or UDim2.new(0, 3, 0.5, 0)

	if not animate then
		self.track.BackgroundColor3 = trackColor
		self.knob.Position = knobPosition
		return
	end

	tween(self.track, { BackgroundColor3 = trackColor })
	tween(self.knob, { Position = knobPosition })
end

---@class Slider
local Slider = {}
Slider.__index = Slider

---Create a new Slider.
---@param parent Instance
---@param text string
---@param value number
---@param callback function
---@param committed function
---@return Slider
function Slider.new(parent, text, value, callback, committed)
	local self = setmetatable({}, Slider)
	self.value = value
	self.callback = callback
	self.dragging = false

	local row = create("Frame", {
		Parent = parent,
		BackgroundColor3 = THEME.surface,
		Size = UDim2.new(1, 0, 0, 50),
	})
	addCorner(row, 8)

	createLabel(row, text, {
		Position = UDim2.fromOffset(10, 6),
		Size = UDim2.new(0.6, 0, 0, 16),
	})

	self.valueLabel = createLabel(row, "", {
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.new(1, -10, 0, 6),
		Size = UDim2.fromOffset(50, 16),
		TextColor3 = THEME.subtext,
		TextXAlignment = Enum.TextXAlignment.Right,
	})

	self.track = create("Frame", {
		Parent = row,
		AnchorPoint = Vector2.new(0, 0.5),
		BackgroundColor3 = THEME.track,
		Position = UDim2.new(0, 10, 0, 36),
		Size = UDim2.new(1, -20, 0, 6),
	})
	addCorner(self.track, 3)

	self.fill = create("Frame", {
		Parent = self.track,
		BackgroundColor3 = THEME.accent,
		Size = UDim2.new(value, 0, 1, 0),
	})
	addCorner(self.fill, 3)

	self.knob = create("Frame", {
		Parent = self.track,
		AnchorPoint = Vector2.new(0.5, 0.5),
		BackgroundColor3 = THEME.white,
		Position = UDim2.new(value, 0, 0.5, 0),
		Size = UDim2.fromOffset(14, 14),
	})
	addCorner(self.knob, 7)

	-- A taller invisible button makes dragging easier on touch screens.
	local hitbox = create("TextButton", {
		Parent = row,
		BackgroundTransparency = 1,
		Position = UDim2.fromOffset(0, 22),
		Size = UDim2.new(1, 0, 0, 28),
		Text = "",
	})

	hitbox.InputBegan:Connect(function(input)
		if not isPress(input) then
			return
		end

		self.dragging = true
		self:drag(input.Position.X)

		input.Changed:Connect(function()
			if input.UserInputState ~= Enum.UserInputState.End then
				return
			end

			self.dragging = false

			if committed then
				committed(self.value)
			end
		end)
	end)

	Invisibility.maid:add(userInputService.InputChanged:Connect(function(input)
		local isMove = input.UserInputType == Enum.UserInputType.MouseMovement
			or input.UserInputType == Enum.UserInputType.Touch

		if self.dragging and isMove then
			self:drag(input.Position.X)
		end
	end))

	self:render()
	return self
end

---Move the slider to a screen position.
---@param positionX number
function Slider:drag(positionX)
	local alpha = math.clamp((positionX - self.track.AbsolutePosition.X) / self.track.AbsoluteSize.X, 0, 1)

	-- Snap to steps of five percent.
	self.value = math.floor(alpha * 20 + 0.5) / 20
	self:render()
	self.callback(self.value)
end

---Update the visuals of the slider.
function Slider:render()
	self.fill.Size = UDim2.new(self.value, 0, 1, 0)
	self.knob.Position = UDim2.new(self.value, 0, 0.5, 0)
	self.valueLabel.Text = string.format("%d%%", math.floor(self.value * 100 + 0.5))
end

---@class Keybind
local Keybind = {}
Keybind.__index = Keybind

---Create a new Keybind.
---@param parent Instance
---@param text string
---@param keyCode Enum.KeyCode
---@param callback function
---@return Keybind
function Keybind.new(parent, text, keyCode, callback)
	local self = setmetatable({}, Keybind)
	self.keyCode = keyCode
	self.callback = callback
	self.waiting = false

	local row = create("Frame", {
		Parent = parent,
		BackgroundColor3 = THEME.surface,
		Size = UDim2.new(1, 0, 0, 32),
	})
	addCorner(row, 8)

	createLabel(row, text, {
		Position = UDim2.fromOffset(10, 0),
		Size = UDim2.new(1, -110, 1, 0),
	})

	self.button = create("TextButton", {
		Parent = row,
		AnchorPoint = Vector2.new(1, 0.5),
		AutoButtonColor = false,
		BackgroundColor3 = THEME.track,
		Font = Enum.Font.GothamMedium,
		Position = UDim2.new(1, -8, 0.5, 0),
		Size = UDim2.fromOffset(84, 22),
		Text = keyCode.Name,
		TextColor3 = THEME.text,
		TextSize = 12,
	})
	addCorner(self.button, 6)

	self.button.Activated:Connect(function()
		self:listen()
	end)

	return self
end

---Wait for the next key press and bind it.
function Keybind:listen()
	if self.waiting then
		return
	end

	self.waiting = true
	Interface.listening = true
	self.button.Text = "Press key"

	local connection
	connection = userInputService.InputBegan:Connect(function(input)
		if input.UserInputType ~= Enum.UserInputType.Keyboard then
			return
		end

		connection:Disconnect()
		self.waiting = false

		-- Escape cancels without changing the bind.
		if input.KeyCode ~= Enum.KeyCode.Escape then
			self.keyCode = input.KeyCode
			self.callback(input.KeyCode)
		end

		self.button.Text = self.keyCode.Name

		-- Defer so the global keybinds ignore this same key press.
		task.defer(function()
			Interface.listening = false
		end)
	end)

	Invisibility.maid:add(connection)
end

---Pick the safest container for the interface.
---@return Instance
local function getContainer()
	if typeof(gethui) == "function" then
		local success, container = pcall(gethui)
		if success and container then
			return container
		end
	end

	return coreGui
end

---Build the window.
function Interface.build()
	local maid = Invisibility.maid
	local minimized = false

	local gui = maid:add(create("ScreenGui", {
		Name = httpService:GenerateGUID(false),
		DisplayOrder = 999,
		ResetOnSpawn = false,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
	}))

	Interface.gui = gui
	maid:add(function()
		Interface.gui = nil
	end)

	local window = create("Frame", {
		Parent = gui,
		BackgroundColor3 = THEME.background,
		ClipsDescendants = true,
		Position = UDim2.new(0, 24, 0.5, -WINDOW_HEIGHT / 2),
		Size = UDim2.fromOffset(WINDOW_WIDTH, WINDOW_HEIGHT),
	})
	addCorner(window, 10)

	create("UIStroke", { Parent = window, Color = THEME.accent, Thickness = 1, Transparency = 0.5 })

	local titleBar = create("Frame", {
		Parent = window,
		BackgroundTransparency = 1,
		Size = UDim2.new(1, 0, 0, TITLE_HEIGHT),
	})

	createLabel(titleBar, "Invisibility", {
		Font = Enum.Font.GothamBold,
		Position = UDim2.fromOffset(12, 0),
		Size = UDim2.new(1, -80, 1, 0),
		TextSize = 14,
	})

	-- Separator under the title bar.
	create("Frame", {
		Parent = window,
		BackgroundColor3 = THEME.surface,
		Position = UDim2.fromOffset(0, TITLE_HEIGHT),
		Size = UDim2.new(1, 0, 0, 1),
	})

	local body = create("Frame", {
		Parent = window,
		BackgroundTransparency = 1,
		Position = UDim2.fromOffset(0, TITLE_HEIGHT + 1),
		Size = UDim2.new(1, 0, 1, -(TITLE_HEIGHT + 1)),
	})

	local tabBar = create("Frame", {
		Parent = body,
		BackgroundTransparency = 1,
		Position = UDim2.fromOffset(10, 8),
		Size = UDim2.new(1, -20, 0, 28),
	})

	create("UIListLayout", {
		Parent = tabBar,
		FillDirection = Enum.FillDirection.Horizontal,
		Padding = UDim.new(0, 6),
		SortOrder = Enum.SortOrder.LayoutOrder,
	})

	local pages = create("Frame", {
		Parent = body,
		BackgroundTransparency = 1,
		Position = UDim2.fromOffset(10, 44),
		Size = UDim2.new(1, -20, 1, -52),
	})

	local tabs = {}

	---Show one tab and hide the others.
	---@param name string
	local function selectTab(name)
		for tabName, tab in tabs do
			local selected = tabName == name
			tab.button.BackgroundColor3 = selected and THEME.accent or THEME.surface
			tab.button.TextColor3 = selected and THEME.white or THEME.subtext
			tab.page.Visible = selected
		end
	end

	---Add a tab and return its page.
	---@param name string
	---@return Frame
	local function addTab(name)
		local button = create("TextButton", {
			Parent = tabBar,
			AutoButtonColor = false,
			Font = Enum.Font.GothamMedium,
			Size = UDim2.new(0.5, -3, 1, 0),
			Text = name,
			TextSize = 13,
		})
		addCorner(button, 8)

		local page = create("Frame", {
			Parent = pages,
			BackgroundTransparency = 1,
			Size = UDim2.new(1, 0, 1, 0),
			Visible = false,
		})

		create("UIListLayout", {
			Parent = page,
			Padding = UDim.new(0, 6),
			SortOrder = Enum.SortOrder.LayoutOrder,
		})

		button.Activated:Connect(function()
			selectTab(name)
		end)

		tabs[name] = { button = button, page = page }
		return page
	end

	local mainPage = addTab("Main")
	local settingsPage = addTab("Settings")

	-- Status card.
	local card = create("Frame", {
		Parent = mainPage,
		BackgroundColor3 = THEME.surface,
		Size = UDim2.new(1, 0, 0, 50),
	})
	addCorner(card, 8)

	local dot = create("Frame", {
		Parent = card,
		AnchorPoint = Vector2.new(0, 0.5),
		BackgroundColor3 = THEME.subtext,
		Position = UDim2.new(0, 12, 0.5, 0),
		Size = UDim2.fromOffset(10, 10),
	})
	addCorner(dot, 5)

	local stateLabel = createLabel(card, "Visible", {
		Font = Enum.Font.GothamBold,
		Position = UDim2.fromOffset(32, 7),
		Size = UDim2.new(1, -100, 0, 18),
		TextSize = 14,
	})

	local detailLabel = createLabel(card, "", {
		Position = UDim2.fromOffset(32, 26),
		Size = UDim2.new(1, -100, 0, 16),
		TextColor3 = THEME.subtext,
		TextSize = 11,
	})

	local pingLabel = createLabel(card, "", {
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -10, 0.5, 0),
		Size = UDim2.fromOffset(60, 18),
		TextColor3 = THEME.subtext,
		TextSize = 11,
		TextXAlignment = Enum.TextXAlignment.Right,
	})

	-- Main actions.
	local toggleButton = createButton(mainPage, "Enable invisibility", 38)
	toggleButton.Activated:Connect(Invisibility.toggle)

	local resyncButton = createButton(mainPage, "Hold to resync", 34)
	resyncButton.InputBegan:Connect(function(input)
		if not isPress(input) then
			return
		end

		Invisibility.reveal()

		input.Changed:Connect(function()
			if input.UserInputState == Enum.UserInputState.End then
				Invisibility.conceal()
			end
		end)
	end)

	local reparkButton = createButton(mainPage, "Re-park", 30)
	reparkButton.Activated:Connect(Invisibility.refresh)

	createLabel(mainPage, "Menu key: " .. MENU_KEY.Name, {
		Size = UDim2.new(1, 0, 0, 16),
		TextColor3 = THEME.subtext,
		TextSize = 11,
		TextXAlignment = Enum.TextXAlignment.Center,
	})

	-- Settings.
	Keybind.new(settingsPage, "Toggle key", Invisibility.keys.toggle, function(keyCode)
		Invisibility.keys.toggle = keyCode
		Config.values.toggleKey = keyCode.Name
		Config.save()
	end)

	Keybind.new(settingsPage, "Resync key", Invisibility.keys.reveal, function(keyCode)
		Invisibility.keys.reveal = keyCode
		Config.values.revealKey = keyCode.Name
		Config.save()
	end)

	Switch.new(settingsPage, "Show self translucent", Config.values.ghost, function(value)
		Config.values.ghost = value
		Config.save()
		Invisibility.refreshGhost()
	end)

	Switch.new(settingsPage, "Notifications", Config.values.notifications, function(value)
		Config.values.notifications = value
		Config.save()
	end)

	Slider.new(settingsPage, "Self transparency", Config.values.ghostTransparency, function(value)
		Config.values.ghostTransparency = value
		Invisibility.refreshGhost()
	end, Config.save)

	---Add a button to the title bar.
	---@param text string
	---@param offset number
	---@param callback function
	local function addTitleButton(text, offset, callback)
		local button = create("TextButton", {
			Parent = titleBar,
			AnchorPoint = Vector2.new(1, 0.5),
			AutoButtonColor = false,
			BackgroundTransparency = 1,
			Font = Enum.Font.GothamBold,
			Position = UDim2.new(1, offset, 0.5, 0),
			Size = UDim2.fromOffset(28, 28),
			Text = text,
			TextColor3 = THEME.subtext,
			TextSize = 18,
		})

		button.Activated:Connect(callback)
	end

	-- Close unloads the script, minimize collapses the window.
	addTitleButton(utf8.char(0x00D7), -6, Invisibility.detach)
	addTitleButton(utf8.char(0x2013), -36, function()
		minimized = not minimized
		body.Visible = not minimized
		tween(window, { Size = UDim2.fromOffset(WINDOW_WIDTH, minimized and TITLE_HEIGHT or WINDOW_HEIGHT) })
	end)

	-- Drag the window by its title bar.
	local dragStart = nil
	local startPosition = nil

	titleBar.InputBegan:Connect(function(input)
		if not isPress(input) then
			return
		end

		dragStart = input.Position
		startPosition = window.Position

		input.Changed:Connect(function()
			if input.UserInputState == Enum.UserInputState.End then
				dragStart = nil
			end
		end)
	end)

	maid:add(userInputService.InputChanged:Connect(function(input)
		local isMove = input.UserInputType == Enum.UserInputType.MouseMovement
			or input.UserInputType == Enum.UserInputType.Touch

		if not dragStart or not isMove then
			return
		end

		local delta = input.Position - dragStart
		window.Position = UDim2.new(
			startPosition.X.Scale,
			startPosition.X.Offset + delta.X,
			startPosition.Y.Scale,
			startPosition.Y.Offset + delta.Y
		)
	end))

	---Reflect the current state in the window.
	---@param state string
	local function update(state)
		local style = STATE_STYLES[state]
		stateLabel.Text = style.text
		detailLabel.Text = style.detail

		tween(dot, { BackgroundColor3 = style.color })
		tween(toggleButton, { BackgroundColor3 = Invisibility.wanted and THEME.accent or THEME.surface })

		toggleButton.Text = Invisibility.wanted and "Disable invisibility" or "Enable invisibility"
	end

	Invisibility.stateChanged:connect(update)
	update(Invisibility.state)

	-- Keep the ping readout fresh until the window is closed.
	local alive = true
	maid:add(function()
		alive = false
	end)

	task.spawn(function()
		while alive do
			pingLabel.Text = math.floor(getPing() * 1000 + 0.5) .. " ms"
			task.wait(1)
		end
	end)

	selectTab("Main")

	-- Fall back to the player gui if the executor container is not usable.
	local success = pcall(function()
		gui.Parent = getContainer()
	end)

	if not success or not gui.Parent then
		gui.Parent = localPlayer:WaitForChild("PlayerGui")
	end
end

---Show or hide the whole window.
function Interface.toggleVisibility()
	if Interface.gui then
		Interface.gui.Enabled = not Interface.gui.Enabled
	end
end

---Handle keybinds.
---@param input InputObject
---@param processed boolean
local function onInputBegan(input, processed)
	if processed or Interface.listening then
		return
	end

	if input.KeyCode == MENU_KEY then
		return Interface.toggleVisibility()
	end

	if input.KeyCode == Invisibility.keys.toggle then
		return Invisibility.toggle()
	end

	-- Holding the reveal key lets the server see where you really are.
	if input.KeyCode == Invisibility.keys.reveal then
		Invisibility.reveal()
	end
end

---Hide again once the reveal key is released.
---@param input InputObject
local function onInputEnded(input)
	if input.KeyCode == Invisibility.keys.reveal then
		Invisibility.conceal()
	end
end

---Disconnect everything, close the window and make the character visible again.
function Invisibility.detach()
	Invisibility.wanted = false
	Invisibility.revealing = false
	Invisibility.stateChanged:clear()
	Invisibility.release()
	Invisibility.maid:clean()

	if shared.Invisibility == Invisibility then
		shared.Invisibility = nil
	end
end

---Initialize the script.
function Invisibility.init()
	-- Detach the previous instance if the script was executed again.
	if shared.Invisibility then
		shared.Invisibility.detach()
	end

	shared.Invisibility = Invisibility

	Config.load()
	Invisibility.keys.toggle = Config.getKey(Config.values.toggleKey, Enum.KeyCode.V)
	Invisibility.keys.reveal = Config.getKey(Config.values.revealKey, Enum.KeyCode.B)

	Interface.build()

	local maid = Invisibility.maid
	maid:add(userInputService.InputBegan:Connect(onInputBegan))
	maid:add(userInputService.InputEnded:Connect(onInputEnded))
	maid:add(localPlayer.CharacterAdded:Connect(onCharacterAdded))

	-- Hook the current character so respawns are handled.
	if localPlayer.Character then
		task.spawn(onCharacterAdded, localPlayer.Character)
	end
end

---This is called when initialization errors.
---@param error string
local function onInitializeError(error)
	warn("Failed to initialize.")
	warn(error)
	warn(debug.traceback())
	Invisibility.detach()
end

-- Safely initialize and handle errors.
xpcall(Invisibility.init, onInitializeError)
