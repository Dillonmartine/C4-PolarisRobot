-- Pool Robot (iAquaLink / Zodiac / Polaris) - Control4 Experience driver
-- ---------------------------------------------------------------------
-- An Experience (uibutton proxy) driver with a driver-hosted web UI.
-- Tapping the Pool Robot icon in the Control4 app opens a control page
-- (www/ui/index.html) where the user can:
--   * see the robot's live status, time remaining and canister state
--   * start / stop a cleaning cycle
--   * change the cleaning mode (Floor Only, Floor & Walls, ...)
--   * add or remove cleaning time in steps (the robot's "stepper")
--
-- The page talks to this driver through the UI Button proxy's
-- JavaScript API: C4.sendCommand() for commands, and DataToUI messages
-- (C4:SendDataToUI) for status pushes.
--
-- Cloud API (reverse-engineered from the iAquaLink app; unofficial):
--   Login       POST https://prod.zodiac-io.com/users/v1/login
--   Robot list  GET  https://r-api.iaqualink.net/devices.json
--   Status      GET  https://prod.zodiac-io.com/devices/v1/{serial}/shadow
--   Commands    WSS  wss://prod-socket.zodiac-io.com/devices
--     setCleanerState  equipment.robot.state   1=start 0=stop
--     setCleaningMode  equipment.robot.prCyc   cleaning mode (0-3)
--     setCleaningMode  equipment.robot.stepper extra minutes on the cycle
--
-- JSON handled by the bundled dkjson.lua (MIT licensed, David Kolf).
-- ---------------------------------------------------------------------

local json = require("dkjson")

DRIVER_VERSION = "18"

-- ===================== Constants =====================
local LOGIN_URL   = "https://prod.zodiac-io.com/users/v1/login"
local STATUS_URL  = "https://prod.zodiac-io.com/devices/v1/%s/shadow"
local DEVICES_URL = "https://r-api.iaqualink.net/devices.json"
local API_KEY     = "EOOEMOW4YR6QNB07" -- public app key embedded in the iAquaLink app
local WS_HOST     = "prod-socket.zodiac-io.com"
local WS_PORT     = 443
local WS_PATH     = "/devices"
NET_BINDING       = 6001
PROXY_BINDING     = 5001

-- Behind an Imperva WAF that 403s requests without an app-like
-- User-Agent -- mirror what the real iAquaLink app sends.
local USER_AGENT = "iAqualink/956 CFNetwork/3860.600.12 Darwin/25.5.0"

-- Devices whose name (case-insensitive) is in this set are left out of
-- the "Robot" dropdown.
local EXCLUDED_DEVICE_NAMES = { ["vr"] = true }
local NO_ROBOTS_ITEM = "(no robots found - use Refresh Robot List)"

MIN_POLL_INTERVAL_SECONDS = 15   -- floor for the scheduled poll
UI_REFRESH_MIN_SECONDS    = 10   -- the UI can't force a poll more often than this
COMMAND_ACK_TIMEOUT       = 8    -- seconds to wait for the cloud to echo a command
COMMAND_DEADLINE          = 30   -- hard limit for a whole command (login + connect + send)
UNCONFIRMED_STEP_DELAY    = 2    -- seconds between messages that expect no echo
POST_COMMAND_POLL_DELAY   = 4    -- seconds after a command before re-reading status
OFFLINE_TEXT = "Robot didn't respond - it may be offline. Check that it's in the pool, powered on and connected in the iAquaLink app."
OFFLINE_REPORTED_TEXT = "The robot is offline. Check that it's in the pool, powered on and connected in the iAquaLink app."
DEFAULT_STEP_MINUTES      = 15   -- used when the robot doesn't report stepperAdjTime
MAX_EXTRA_MINUTES         = 240  -- upper bound for the stepper

-- Cleaning modes for the VR / Vortex family (equipment.robot.prCyc).
-- durationKey is the matching entry in equipment.robot.durations.
-- Mapping comes from community captures of VR robots (RA 65xx iQ,
-- Polaris VRX iQ+); other families use different codes.
MODES = {
	[0] = { name = "Waterline Only",      short = "Waterline",     durationKey = "waterTim" },
	[1] = { name = "Floor Only",          short = "Floor",         durationKey = "quickTim" },
	[2] = { name = "Smart Floor & Walls", short = "Smart",         durationKey = "smartTim" },
	[3] = { name = "Floor & Walls",       short = "Floor & Walls", durationKey = "deepTim" },
}
MODE_ORDER = { 1, 3, 2, 0 } -- display order in the UI and Composer

ROBOT_STATES = { [0] = "Idle", [1] = "Cleaning", [2] = "Paused", [3] = "Returning" }

-- ===================== Driver state =====================
gDebugMode = "Off"

-- auth
gIdToken = nil        -- Cognito id_token (bearer for shadow + websocket)
gUserId = nil         -- account user id
gAuthToken = nil      -- legacy authentication_token (devices.json)
gLoginTicket = nil
gAfterLogin = {}      -- set of things to do once login completes: poll / devices / commands

-- http tickets
gStatusTicket = nil
gDevicesTicket = nil
gDevicesRetried = false
gStatusRetried = false
gLastPollTime = 0

-- robot list
gRobotLabels = {}     -- dropdown label -> serial

-- robot status (merged from shadow polls and websocket reports)
gStatus = {}
gStatusKnown = false  -- at least one report received since boot
gPrevState = nil      -- last robot.state seen, for Cleaning Started/Stopped events
gPrevError = nil      -- last errorState seen, for the Robot Error event
gCanisterFull = nil   -- last canister flag (true/false), nil = unknown

-- websocket session
gWsSerial = nil
gWsConnected = false
gWsHandshakeDone = false
gWsAuthorized = false
gWsBuffer = ""
gWsKey = nil
gWsFragment = nil
gCmdQueue = {}        -- pending robot commands, sent in order once authorized
gInFlight = nil       -- command sent and awaiting the cloud's echo
gBusyText = nil       -- shown in the UI while commands are in progress
gLastError = nil      -- last command/connection problem, shown in the UI
gLastErrorIsOffline = false
gPrevActive = nil     -- was the robot cleaning at the last report (for events)

-- timers
gPollTimerId = nil
gTickTimerId = nil
gStepTimerId = nil
gPostCmdTimerId = nil
gUrlTimer1 = nil
gUrlTimer2 = nil
gCmdDeadlineTimer = nil
gIconState = nil      -- last icon sent to the proxy

-- ===================== Logging =====================
-- C4:ErrorLog always writes to the driver log. print() reaches Composer's
-- Lua tab only when Debug Mode is Print and C4:AllowExecute(true) is set.
function DebugPrint(msg)
	msg = "Pool Robot: " .. tostring(msg)
	C4:ErrorLog(msg)
	if gDebugMode == "Print" then
		print(msg)
	end
end

function SetStatusText(text)
	C4:UpdateProperty("Status", text)
	gStatusText = text
end

-- ===================== Small helpers =====================

-- C4:KillTimer returns 0 rather than nil, so "id = C4:KillTimer(id)" leaves
-- a non-nil id behind and the timer still looks active. Always clear timers
-- through this helper, which returns nil.
function StopTimer(id)
	if id ~= nil and id ~= 0 then
		C4:KillTimer(id)
	end
	return nil
end

function TimerActive(id)
	return id ~= nil and id ~= 0
end
function Trim(s)
	return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

function XmlEscape(s)
	return (tostring(s):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
end

function Now()
	return os.time()
end

function HaveCredentials()
	local email, password = Properties["Email"], Properties["Password"]
	return email ~= nil and email ~= "" and password ~= nil and password ~= ""
end

function GetSelectedSerial()
	local serial = PersistData["RobotSerial"]
	if serial == nil or serial == "" then
		serial = Properties["Robot Serial"]
	end
	if serial == nil or serial == "" then
		return nil
	end
	return serial
end

function GetSelectedLabel()
	return PersistData["RobotLabel"] or GetSelectedSerial() or ""
end

-- Accepts a mode as a number (0-3), a numeric string, or a mode name
-- ("Floor & Walls", "floor and walls", "Smart", ...). Returns the prCyc
-- code or nil.
function ParseMode(value)
	if value == nil then
		return nil
	end
	local n = tonumber(value)
	if n ~= nil and MODES[n] ~= nil then
		return n
	end
	local key = string.lower(Trim(value)):gsub(" and ", " & ")
	for code, m in pairs(MODES) do
		if string.lower(m.name) == key or string.lower(m.short) == key then
			return code
		end
	end
	return nil
end

-- Params from the web page can arrive as a table, as a JSON string, or as
-- a table holding the JSON string under a single key (varies by Navigator).
function NormalizeParams(tParams)
	if type(tParams) == "string" then
		local t = json.decode(tParams)
		return type(t) == "table" and t or {}
	end
	if type(tParams) ~= "table" then
		return {}
	end
	local only, count = nil, 0
	for _, v in pairs(tParams) do
		count = count + 1
		only = v
	end
	if count == 1 and type(only) == "string" and string.match(only, "^%s*{") then
		local t = json.decode(only)
		if type(t) == "table" then
			return t
		end
	end
	return tParams
end

function ParamValue(tParams, ...)
	tParams = NormalizeParams(tParams)
	for _, k in ipairs({ ... }) do
		if tParams[k] ~= nil then
			return tParams[k]
		end
		if tParams[string.upper(k)] ~= nil then
			return tParams[string.upper(k)]
		end
		if tParams[string.lower(k)] ~= nil then
			return tParams[string.lower(k)]
		end
	end
	return nil
end

-- ===================== Driver lifecycle =====================

function OnDriverInit()
	-- Control4 lists most APIs (timers, properties, network, proxy messages)
	-- as unsafe before OnDriverLateInit, so only variables are created here.
	C4:AllowExecute(true)
	gDebugMode = Properties["Debug Mode"] or "Off"
	C4:AddVariable("ROBOT_STATE", "Unknown", "STRING", true, false)
	C4:AddVariable("IS_CLEANING", "0", "BOOL", true, false)
	C4:AddVariable("CLEANING_MODE", "", "STRING", true, false)
	C4:AddVariable("TIME_REMAINING", "0", "NUMBER", true, false)
	C4:AddVariable("CANISTER_FULL", "0", "BOOL", true, false)
	C4:AddVariable("ROBOT_ONLINE", "1", "BOOL", true, false)
end

function OnDriverLateInit()
	SetStatusText("Starting")
	C4:UpdateProperty("Driver Version", DRIVER_VERSION)

	C4:CreateNetworkConnection(NET_BINDING, WS_HOST, "SSL")
	C4:NetPortOptions(NET_BINDING, WS_PORT, "SSL", {})

	-- Restore the selected robot so the dropdown shows it before the
	-- device list is fetched again (falls back to the v10 free-text serial).
	local serial = GetSelectedSerial()
	if serial ~= nil then
		local label = GetSelectedLabel()
		SetSelectedRobot(label, serial)
		C4:UpdatePropertyList("Robot", label, label)
	end

	-- Restore the canister flag so a reboot doesn't re-fire Canister Full.
	if PersistData["CanisterFull"] ~= nil then
		gCanisterFull = PersistData["CanisterFull"]
		C4:UpdateProperty("Canister", gCanisterFull and "Full" or "OK")
		C4:SetVariable("CANISTER_FULL", gCanisterFull and "1" or "0")
	end

	RestartPolling()
	gTickTimerId = C4:AddTimer(60, "SECONDS", true)
	DebugPrint("driver started (v" .. DRIVER_VERSION .. ")")

	-- The UI Button proxy ignores URL_CHANGED / ICON_CHANGED sent before it's
	-- ready, so publish shortly after start-up and again later as a safety
	-- net (same fix as the Hatch driver).
	PublishUrlAndIcon()
	gUrlTimer1 = C4:AddTimer(3, "SECONDS", false)
	gUrlTimer2 = C4:AddTimer(20, "SECONDS", false)
	if HaveCredentials() then
		RefreshRobotList()
	end
	PollStatus(true)
end

function OnDriverDestroyed()
	CloseWebSocket()
	for _, id in ipairs({ gPollTimerId, gTickTimerId, gPostCmdTimerId, gUrlTimer1, gUrlTimer2, gStepTimerId, gCmdDeadlineTimer }) do
		StopTimer(id)
	end
end

function PackageName()
	local ok, f = pcall(function() return C4:GetDriverFileName() end)
	if ok and f ~= nil and f ~= "" then
		return (tostring(f):gsub("%.c4z$", ""))
	end
	return "PoolRobotButton"
end

-- ?d= lets the page ignore status pushes from other Pool Robot drivers
-- (SendDataToUI reaches every open driver page).
function UiUrl()
	return string.format("controller://driver/%s/ui/index.html?d=%s",
		PackageName(), tostring(C4:GetDeviceID()))
end

function PublishUrlAndIcon()
	C4:SendToProxy(PROXY_BINDING, "URL_CHANGED", { url = UiUrl() })
	gIconState = nil -- force a resend
	SetIcon(IsActiveState(gStatus.state))
end

function OnPropertyChanged(sProperty)
	if sProperty == "Debug Mode" then
		gDebugMode = Properties["Debug Mode"]
		DebugPrint("Debug Mode set to " .. tostring(gDebugMode))
	elseif sProperty == "Email" or sProperty == "Password" then
		gIdToken, gUserId, gAuthToken = nil, nil, nil
		if HaveCredentials() then
			RefreshRobotList()
		end
	elseif sProperty == "Robot" then
		local label = Properties["Robot"]
		local serial = gRobotLabels[label] or SerialFromLabel(label)
		if serial ~= nil and serial ~= "" then
			local changed = serial ~= GetSelectedSerial()
			SetSelectedRobot(label, serial)
			DebugPrint("selected robot " .. tostring(label))
			if changed then
				gStatus, gStatusKnown, gPrevState, gPrevError, gPrevActive = {}, false, nil, nil, nil
				PollStatus(true)
			end
		end
	elseif sProperty == "Poll Interval (Seconds)" then
		RestartPolling()
	elseif sProperty == "UI Theme" or sProperty == "Temperature Units" then
		PushStatusToUI()
	end
end

function RestartPolling()
	gPollTimerId = StopTimer(gPollTimerId)
	local interval = tonumber(Properties["Poll Interval (Seconds)"])
	if interval == nil or interval <= 0 then
		DebugPrint("scheduled polling disabled")
		return
	end
	if interval < MIN_POLL_INTERVAL_SECONDS then
		interval = MIN_POLL_INTERVAL_SECONDS
	end
	gPollTimerId = C4:AddTimer(interval, "SECONDS", true)
	DebugPrint("polling every " .. tostring(interval) .. "s")
end

function OnTimerExpired(idTimer)
	if idTimer == gPollTimerId then
		PollStatus(true)
	elseif idTimer == gTickTimerId then
		-- No network: recompute time remaining so the property/variable
		-- count down between polls while the robot is cleaning.
		if gStatusKnown and IsActiveState(gStatus.state) then
			PublishStatus(false)
		end
	elseif idTimer == gStepTimerId then
		gStepTimerId = nil
		OnCommandStepDone(false)
	elseif idTimer == gUrlTimer1 or idTimer == gUrlTimer2 then
		if idTimer == gUrlTimer1 then gUrlTimer1 = nil else gUrlTimer2 = nil end
		PublishUrlAndIcon()
	elseif idTimer == gCmdDeadlineTimer then
		gCmdDeadlineTimer = nil
		if gBusyText ~= nil or #gCmdQueue > 0 or gInFlight ~= nil then
			AbortCommands(OFFLINE_TEXT, true)
		end
	elseif idTimer == gPostCmdTimerId then
		gPostCmdTimerId = nil
		PollStatus(true)
	end
end

-- ===================== Commands =====================
-- Every command is reachable three ways: Composer programming / the
-- Actions tab (ExecuteCommand, LUA_ACTION), and the web UI
-- (C4.sendCommand -> ExecuteCommand when async, UIRequest when not).

function HandleCommand(sCommand, tParams)
	DebugPrint("command " .. tostring(sCommand))
	if sCommand == "StartCleaning" then
		CmdSetCleaning(true)
	elseif sCommand == "StopCleaning" then
		CmdSetCleaning(false)
	elseif sCommand == "ToggleCleaning" then
		CmdSetCleaning(not ComputeDerived().cleaning)
	elseif sCommand == "SetCleaningMode" then
		CmdSetMode(ParamValue(tParams, "Mode", "mode"))
	elseif sCommand == "AddTime" then
		CmdAdjustTime(1)
	elseif sCommand == "ReduceTime" then
		CmdAdjustTime(-1)
	elseif sCommand == "SetExtraTime" then
		CmdSetExtraTime(ParamValue(tParams, "Minutes", "minutes"))
	elseif sCommand == "RefreshStatus" then
		PollStatus(true)
	elseif sCommand == "GetStatus" then
		PushStatusToUI()
		PollStatus(false)
	elseif sCommand == "RefreshRobotList" then
		RefreshRobotList()
	else
		return false
	end
	return true
end

function ExecuteCommand(sCommand, tParams)
	if sCommand == "LUA_ACTION" and tParams ~= nil then
		HandleCommand(tParams.ACTION, tParams)
		return
	end
	if not HandleCommand(sCommand, tParams) then
		DebugPrint("unhandled command " .. tostring(sCommand))
	end
end

-- Synchronous UI requests: the reply is delivered to the page's
-- onDataToUi() callback, so always answer with the current status.
gSeenUIRequest = {}

function UIRequest(sCommand, tParams)
	-- Always logged (not just in Debug Mode): the first request of each kind,
	-- so the log shows whether the page is reaching the driver.
	if not gSeenUIRequest[sCommand] then
		gSeenUIRequest[sCommand] = true
		local line = "panel request via Navigator: " .. tostring(sCommand) .. " (params type " .. type(tParams) .. ")"
		C4:ErrorLog("Pool Robot: " .. line)
		print("[Pool Robot] " .. line)
	end
	if sCommand == "PanelLog" then
		local p = NormalizeParams(tParams)
		C4:ErrorLog("Pool Robot panel: " .. tostring(p.m or p.M or ""))
		print("[Pool Robot panel] " .. tostring(p.m or p.M or ""))
		return "<pool_robot/>"
	end
	local ok, err = pcall(HandleCommand, sCommand, NormalizeParams(tParams))
	if not ok then
		DebugPrint("UIRequest " .. tostring(sCommand) .. " failed: " .. tostring(err))
	end
	return StatusXml()
end

function ReceivedFromProxy(idBinding, sCommand, tParams)
	DebugPrint("proxy " .. tostring(sCommand) .. " on binding " .. tostring(idBinding))
	-- With a web view, SELECT means "the user opened the Pool Robot page".
	-- It must NOT start/stop the robot; just make sure the status is fresh.
	if sCommand == "SELECT" then
		PushStatusToUI()
		PollStatus(false)
	elseif sCommand == "GET_URL" or sCommand == "REFRESH" then
		PublishUrlAndIcon()
	end
end

function RequireRobot()
	if not HaveCredentials() then
		ReportProblem("Enter the iAquaLink email and password in Composer")
		return nil
	end
	local serial = GetSelectedSerial()
	if serial == nil then
		ReportProblem("No robot selected")
		return nil
	end
	return serial
end

function ReportProblem(text)
	gLastError = text
	SetStatusText("Error: " .. text)
	PushStatusToUI()
end

function CmdSetCleaning(start)
	if RequireRobot() == nil then
		return
	end
	local state = start and 1 or 0
	QueueRobotCommands({
		{ action = "setCleanerState", desired = { state = state }, confirmKey = "state", confirmValue = state },
	}, start and "Starting..." or "Stopping...")
end

function CmdSetMode(value)
	local code = ParseMode(value)
	if code == nil then
		ReportProblem("Unknown cleaning mode '" .. tostring(value) .. "'")
		return
	end
	if RequireRobot() == nil then
		return
	end
	gStatus.prCyc = code -- optimistic; the next status poll corrects it if the robot refused
	QueueRobotCommands({
		{ action = "setCleaningMode", desired = { prCyc = code }, confirmKey = "prCyc", confirmValue = code },
	}, "Setting " .. MODES[code].name .. "...")
end

function StepMinutes()
	local step = tonumber(gStatus.stepperAdjTime)
	if step == nil or step <= 0 then
		step = DEFAULT_STEP_MINUTES
	end
	return step
end

function CmdAdjustTime(direction)
	local current = tonumber(gStatus.stepper) or 0
	CmdSetExtraTime(current + direction * StepMinutes())
end

-- Sets the stepper (extra minutes added to the selected cycle). Values are
-- rounded to the robot's step size and clamped to 0..MAX_EXTRA_MINUTES.
-- Mirrors the app: a set message followed by a message clearing the
-- desired stepper value.
function CmdSetExtraTime(minutes)
	minutes = tonumber(minutes)
	if minutes == nil then
		ReportProblem("Extra time must be a number of minutes")
		return
	end
	if RequireRobot() == nil then
		return
	end
	local step = StepMinutes()
	minutes = math.floor(minutes / step + 0.5) * step
	if minutes < 0 then minutes = 0 end
	if minutes > MAX_EXTRA_MINUTES then minutes = MAX_EXTRA_MINUTES end
	-- optimistic, so repeated Add/Reduce Time calls build on each other
	gStatus.stepper = minutes
	QueueRobotCommands({
		{ action = "setCleaningMode", desired = { stepper = minutes }, confirmKey = "stepper", confirmValue = minutes },
		{ action = "setCleaningMode", desired = { stepper = json.null } },
	}, "Setting extra time to " .. tostring(minutes) .. " min...")
end

-- ===================== Login =====================

function Login()
	if gLoginTicket ~= nil then
		return
	end
	if not HaveCredentials() then
		ReportProblem("Enter the iAquaLink email and password in Composer")
		gAfterLogin = {}
		return
	end
	local headers = {
		["User-Agent"] = USER_AGENT,
		["Accept"] = "*/*",
		["Content-Type"] = "application/json",
	}
	local body = json.encode({ email = Properties["Email"], password = Properties["Password"] })
	SetStatusText("Logging in...")
	gLoginTicket = C4:urlPost(LOGIN_URL, body, headers)
	DebugPrint("login request sent")
end

function LoginThen(what)
	gAfterLogin[what] = true
	Login()
end

function IsLoggedIn()
	return gIdToken ~= nil and gUserId ~= nil
end

function ForgetSession()
	gIdToken, gUserId, gAuthToken = nil, nil, nil
end

-- Director's async HTTP callback: (idTicket, strData, responseCode, tHeaders, errMsg)
function ReceivedAsync(idTicket, strData, responseCode, tHeaders, errMsg)
	if idTicket == gLoginTicket then
		gLoginTicket = nil
		HandleLoginResponse(strData, responseCode, errMsg)
	elseif idTicket == gStatusTicket then
		gStatusTicket = nil
		HandleStatusResponse(strData, responseCode, errMsg)
	elseif idTicket == gDevicesTicket then
		gDevicesTicket = nil
		HandleDevicesResponse(strData, responseCode, errMsg)
	end
end

function HandleLoginResponse(strData, responseCode, errMsg)
	local pending = gAfterLogin
	gAfterLogin = {}

	local function fail(text, detail)
		DebugPrint(text .. " " .. tostring(detail))
		if pending.commands or #gCmdQueue > 0 then
			AbortCommands(text)
		else
			ReportProblem(text)
		end
	end

	if tonumber(responseCode) ~= 200 then
		return fail("Login failed (" .. tostring(responseCode) .. ")", errMsg)
	end
	local auth = json.decode(strData or "")
	if type(auth) ~= "table" then
		return fail("Login response could not be read", strData)
	end
	local poolOAuth = auth.userPoolOAuth or auth.user_pool_oauth or {}
	gIdToken = poolOAuth.IdToken or poolOAuth.id_token or auth.id_token or auth.IdToken or auth.authentication_token
	gUserId = auth.id or auth.userID or auth.user_id or auth.userId
	gAuthToken = auth.authentication_token or auth.authenticationToken
	if gIdToken == nil or gUserId == nil then
		ForgetSession()
		return fail("Login response missing fields", strData)
	end

	gLastError = nil
	SetStatusText("Logged in")
	if pending.devices then
		FetchDevices()
	end
	if pending.commands and #gCmdQueue > 0 then
		ConnectWebSocket()
	end
	if pending.poll then
		PollStatus(true)
	end
end

-- ===================== Status polling (HTTPS shadow) =====================

-- force=false lets the UI ask for fresh data without hammering the API.
function PollStatus(force)
	local serial = GetSelectedSerial()
	if serial == nil or not HaveCredentials() then
		return
	end
	if not force and (Now() - gLastPollTime) < UI_REFRESH_MIN_SECONDS then
		return
	end
	if gStatusTicket ~= nil then
		return
	end
	if not IsLoggedIn() then
		LoginThen("poll")
		return
	end
	gLastPollTime = Now()
	gStatusTicket = C4:urlGet(string.format(STATUS_URL, serial), {
		["User-Agent"] = USER_AGENT,
		["Accept"] = "*/*",
		["Authorization"] = "Bearer " .. gIdToken,
	})
end

function HandleStatusResponse(strData, responseCode, errMsg)
	local code = tonumber(responseCode)
	if (code == 401 or code == 403) and not gStatusRetried then
		gStatusRetried = true
		ForgetSession()
		LoginThen("poll")
		return
	end
	gStatusRetried = false

	if code ~= 200 then
		DebugPrint("status poll failed: " .. tostring(responseCode) .. " " .. tostring(errMsg))
		gLastError = "Couldn't reach iAquaLink (" .. tostring(responseCode) .. ")"
		PushStatusToUI()
		return
	end

	local shadow = json.decode(strData or "")
	local reported = type(shadow) == "table" and type(shadow.state) == "table" and shadow.state.reported
	if type(reported) ~= "table" then
		DebugPrint("status response missing state.reported: " .. tostring(strData))
		return
	end
	if gLastError ~= nil and string.find(gLastError, "Couldn't reach iAquaLink", 1, true) then
		gLastError = nil
	end
	ApplyReportedBlock(reported)
end

-- ===================== Status model =====================

local REPORT_FIELDS = {
	"state", "prCyc", "cycleStartTime", "durations", "stepper", "stepperAdjTime",
	"canister", "errorState", "errorCode", "totalHours", "firstSmrtFlag",
}

-- state.reported.aws.status is the cloud's view of the robot's own
-- connection: "connected" when it's online. aws.timestamp is when the robot
-- last talked to the cloud, in milliseconds.
function RobotOnline()
	if gStatus.awsStatus == nil or gStatus.awsStatus == "" then
		return nil -- unknown (older firmware or no report yet)
	end
	return string.lower(gStatus.awsStatus) == "connected"
end

-- Applies a whole reported block (aws + equipment.robot) from the shadow
-- poll or a websocket message.
function ApplyReportedBlock(reported)
	if type(reported.aws) == "table" then
		if reported.aws.status ~= nil and reported.aws.status ~= json.null then
			gStatus.awsStatus = tostring(reported.aws.status)
		end
		local ts = tonumber(reported.aws.timestamp)
		if ts ~= nil then
			gStatus.lastContact = ts > 1e11 and math.floor(ts / 1000) or ts
		end
		if RobotOnline() and gLastErrorIsOffline then
			gLastError = nil
			gLastErrorIsOffline = false
		end
	end
	local robot = type(reported.equipment) == "table" and reported.equipment.robot
	ApplyRobotReport(type(robot) == "table" and robot or {})
end

-- Merges an equipment.robot report into gStatus and publishes it everywhere.
function ApplyRobotReport(robot)
	if type(robot) ~= "table" then
		return
	end
	for _, k in ipairs(REPORT_FIELDS) do
		if robot[k] ~= nil and robot[k] ~= json.null then
			gStatus[k] = robot[k]
		end
	end
	if type(robot.sensors) == "table" and type(robot.sensors.sns_1) == "table" then
		local t = robot.sensors.sns_1.val or robot.sensors.sns_1.state
		if tonumber(t) ~= nil and tonumber(t) > 0 then
			gStatus.temperature = tonumber(t)
		end
	end
	gStatus.updated = Now()
	gStatusKnown = true
	UpdateCanister(robot.canister)
	PublishStatus(true)
end

function IsActiveState(state)
	return state == 1 or state == 3
end

-- Cycle length (minutes) for a mode from the robot's durations table.
-- Before the robot has learned its Smart cycle, smartTim is 0 and the
-- app uses firstSmartTim instead.
function ModeMinutes(code)
	local d = gStatus.durations
	local m = MODES[code]
	if type(d) ~= "table" or m == nil then
		return nil
	end
	local minutes = tonumber(d[m.durationKey])
	if code == 2 and (minutes == nil or minutes == 0) and tonumber(d.firstSmartTim) then
		minutes = tonumber(d.firstSmartTim)
	end
	return minutes
end

function ComputeDerived()
	local s = gStatus
	local d = {}
	d.state = tonumber(s.state)
	d.stateText = gStatusKnown and (ROBOT_STATES[d.state] or ("State " .. tostring(s.state))) or "Unknown"
	d.cleaning = IsActiveState(d.state)
	d.online = RobotOnline()
	if d.online == false then
		-- the last reported state is stale while the robot is offline
		d.stateText = "Offline"
		d.cleaning = false
	end
	d.mode = tonumber(s.prCyc)
	d.modeName = d.mode ~= nil and MODES[d.mode] ~= nil and MODES[d.mode].name or ""
	d.baseMinutes = d.mode ~= nil and ModeMinutes(d.mode) or nil
	d.extraMinutes = tonumber(s.stepper) or 0
	d.stepMinutes = StepMinutes()
	d.totalMinutes = d.baseMinutes ~= nil and (d.baseMinutes + d.extraMinutes) or nil
	d.cycleStart = tonumber(s.cycleStartTime) or 0
	d.endEpoch = 0
	d.remainingMinutes = 0
	if d.cycleStart > 0 and d.totalMinutes ~= nil then
		d.endEpoch = d.cycleStart + d.totalMinutes * 60
		if d.cleaning and d.endEpoch > Now() then
			d.remainingMinutes = math.ceil((d.endEpoch - Now()) / 60)
		end
	end
	d.errorState = tonumber(s.errorState) or 0
	d.errorCode = tonumber(s.errorCode) or 0
	return d
end

-- Pushes the current status to properties, variables, icon, events and
-- the web UI. fireEvents=false is used by the local countdown tick.
function PublishStatus(fireEvents)
	local d = ComputeDerived()

	C4:UpdateProperty("Current State", d.stateText)
	C4:UpdateProperty("Cleaning Mode", d.modeName ~= "" and d.modeName or "Unknown")
	C4:UpdateProperty("Cycle Time", d.totalMinutes ~= nil
		and string.format("%d min (%d + %d extra)", d.totalMinutes, d.baseMinutes, d.extraMinutes) or "Unknown")
	C4:UpdateProperty("Time Remaining", d.cleaning and (tostring(d.remainingMinutes) .. " min") or "-")
	C4:UpdateProperty("Error", d.errorState ~= 0 and ("Code " .. tostring(d.errorState)) or "None")

	C4:SetVariable("ROBOT_STATE", d.stateText)
	C4:SetVariable("ROBOT_ONLINE", d.online == false and "0" or "1")
	C4:SetVariable("IS_CLEANING", d.cleaning and "1" or "0")
	C4:SetVariable("CLEANING_MODE", d.modeName)
	C4:SetVariable("TIME_REMAINING", tostring(d.remainingMinutes))

	SetIcon(d.cleaning)
	if gBusyText == nil and gLastError == nil then
		SetStatusText(d.stateText)
	end

	if fireEvents and d.state ~= nil then
		if gPrevActive ~= nil and d.cleaning ~= gPrevActive then
			C4:FireEvent(d.cleaning and "Cleaning Started" or "Cleaning Stopped")
		end
		gPrevActive = d.cleaning
		gPrevState = d.state
		if gPrevError ~= nil and d.errorState ~= 0 and gPrevError == 0 then
			C4:FireEvent("Robot Error")
		end
		gPrevError = d.errorState
	end

	PushStatusToUI(d)
end

function SetIcon(cleaning)
	local icon = cleaning and "Selected" or "Default"
	if icon == gIconState then
		return
	end
	gIconState = icon
	C4:SendToProxy(PROXY_BINDING, "ICON_CHANGED", {
		icon = cleaning and "Selected" or "Default",
		icon_description = cleaning and "Cleaning" or "Idle",
	})
end

-- equipment.robot.canister: 0 = OK, 1 = needs emptying (community
-- reverse-engineering of VR robots). Events fire only on a change.
function UpdateCanister(value)
	local n = tonumber(value)
	if n == nil then
		return
	end
	local isFull = n ~= 0
	C4:UpdateProperty("Canister", isFull and "Full" or "OK")
	C4:SetVariable("CANISTER_FULL", isFull and "1" or "0")
	if isFull == gCanisterFull then
		return
	end
	local wasKnown = gCanisterFull ~= nil
	gCanisterFull = isFull
	PersistData["CanisterFull"] = isFull
	if isFull then
		C4:FireEvent("Canister Full")
	elseif wasKnown then
		C4:FireEvent("Canister Emptied")
	end
end

-- ===================== Web UI =====================

function BuildUiStatus(d)
	d = d or ComputeDerived()
	local modes = {}
	for _, code in ipairs(MODE_ORDER) do
		table.insert(modes, { id = code, name = MODES[code].name, minutes = ModeMinutes(code) })
	end
	local canister = "Unknown"
	if gCanisterFull ~= nil then
		canister = gCanisterFull and "Full" or "OK"
	end
	local configured = HaveCredentials() and GetSelectedSerial() ~= nil
	return {
		v = 1,
		dev = tostring(C4:GetDeviceID()),
		theme = string.lower(Properties["UI Theme"] or "Auto"),
		configured = configured,
		known = gStatusKnown,
		robot = GetSelectedLabel(),
		state = d.state,
		stateText = d.stateText,
		cleaning = d.cleaning,
		online = d.online,
		lastContact = gStatus.lastContact or 0,
		mode = d.mode,
		modeName = d.modeName,
		modes = modes,
		baseMinutes = d.baseMinutes,
		extraMinutes = d.extraMinutes,
		stepMinutes = d.stepMinutes,
		maxExtraMinutes = MAX_EXTRA_MINUTES,
		totalMinutes = d.totalMinutes,
		cycleStart = d.cycleStart,
		endEpoch = d.endEpoch,
		remainingMinutes = d.remainingMinutes,
		canister = canister,
		errorState = d.errorState,
		errorCode = d.errorCode,
		temperature = gStatus.temperature, -- Celsius, as the robot reports it
		tempUnit = Properties["Temperature Units"] == "Celsius" and "C" or "F",
		totalHours = tonumber(gStatus.totalHours),
		busy = gBusyText ~= nil,
		busyText = gBusyText or "",
		problem = gLastError or "",
		updated = gStatus.updated or 0,
		now = Now(),
	}
end

-- The page receives this as JSON (Broker converts DataToUI XML to JSON);
-- the status itself is a JSON string inside one element so the page
-- doesn't depend on how Broker maps nested XML.
function StatusXml(d)
	return "<pool_robot>" .. XmlEscape(json.encode(BuildUiStatus(d))) .. "</pool_robot>"
end

function PushStatusToUI(d)
	C4:SendDataToUI(StatusXml(d))
end

-- ===================== Robot list (dropdown) =====================

function MakeRobotLabel(name, serial)
	name = Trim(tostring(name or ""):gsub(",", " "):gsub("%s+", " "))
	if name == "" or name == serial then
		return serial
	end
	return name .. " (" .. serial .. ")"
end

function SerialFromLabel(label)
	if label == nil or label == "" or label == NO_ROBOTS_ITEM then
		return nil
	end
	return string.match(label, "%(([^%(%)]+)%)%s*$") or label
end

function SetSelectedRobot(label, serial)
	gRobotLabels[label] = serial
	PersistData["RobotSerial"] = serial
	PersistData["RobotLabel"] = label
	C4:UpdateProperty("Robot Serial", serial)
	if serial ~= gWsSerial then
		gWsSerial = nil
	end
end

function RefreshRobotList()
	if not HaveCredentials() then
		ReportProblem("Enter the iAquaLink email and password in Composer")
		return
	end
	if gAuthToken ~= nil and gUserId ~= nil then
		FetchDevices()
	else
		LoginThen("devices")
	end
end

function FetchDevices()
	if gDevicesTicket ~= nil then
		return
	end
	local url = DEVICES_URL .. "?api_key=" .. API_KEY ..
		"&authentication_token=" .. tostring(gAuthToken) ..
		"&user_id=" .. tostring(gUserId)
	SetStatusText("Loading robot list...")
	gDevicesTicket = C4:urlGet(url, { ["User-Agent"] = USER_AGENT, ["Accept"] = "application/json" })
end

function HandleDevicesResponse(strData, responseCode, errMsg)
	local code = tonumber(responseCode)
	if (code == 401 or code == 403) and not gDevicesRetried then
		gDevicesRetried = true
		ForgetSession()
		LoginThen("devices")
		return
	end
	gDevicesRetried = false

	if code ~= 200 then
		SetStatusText("Robot list failed (" .. tostring(responseCode) .. ")")
		DebugPrint("device list failed: " .. tostring(errMsg) .. " " .. tostring(strData))
		return
	end

	local data = json.decode(strData or "")
	if type(data) == "table" and data[1] == nil and type(data.devices) == "table" then
		data = data.devices
	end
	if type(data) ~= "table" then
		SetStatusText("Robot list parse error")
		return
	end

	gRobotLabels = {}
	local labels = {}
	for _, dev in ipairs(data) do
		local serial = dev.serial_number or dev.serialNumber or dev.serial
		local name = dev.name or ""
		DebugPrint("device name=" .. tostring(name) .. " type=" .. tostring(dev.device_type) .. " serial=" .. tostring(serial))
		if serial ~= nil and serial ~= "" and not EXCLUDED_DEVICE_NAMES[string.lower(Trim(name))] then
			serial = tostring(serial)
			local label = MakeRobotLabel(name, serial)
			gRobotLabels[label] = serial
			table.insert(labels, label)
		end
	end

	if #labels == 0 then
		C4:UpdatePropertyList("Robot", NO_ROBOTS_ITEM, NO_ROBOTS_ITEM)
		SetStatusText("No robots found on account")
		return
	end

	local current = GetSelectedSerial()
	local selected = labels[1]
	for _, label in ipairs(labels) do
		if gRobotLabels[label] == current then
			selected = label
		end
	end
	C4:UpdatePropertyList("Robot", table.concat(labels, ","), selected)
	C4:UpdateProperty("Robot", selected)
	SetSelectedRobot(selected, gRobotLabels[selected])
	SetStatusText("Found " .. tostring(#labels) .. " robot(s)")
	if gRobotLabels[selected] ~= current then
		gStatus, gStatusKnown, gPrevState, gPrevError, gPrevActive = {}, false, nil, nil, nil
		PollStatus(true)
	else
		PushStatusToUI()
	end
end

-- ===================== Robot command queue (websocket) =====================
-- Commands are queued, then one websocket session is opened: connect ->
-- upgrade -> authorize -> wait for the robot's reported state -> send each
-- queued message, waiting for the cloud to echo it (or a short delay for
-- messages that get no echo) -> close. Nothing is left open.

function QueueRobotCommands(list, busyText)
	for _, c in ipairs(list) do
		table.insert(gCmdQueue, c)
	end
	gBusyText = busyText
	gLastError = nil
	SetStatusText(busyText)
	PushStatusToUI()

	if gInFlight ~= nil or TimerActive(gStepTimerId) or TimerActive(gCmdDeadlineTimer) then
		return -- a session is mid-flight; the queue drains in order
	end
	-- Whatever happens (login hangs, the socket never answers, the robot is
	-- offline), the command gives up and says so within COMMAND_DEADLINE.
	gCmdDeadlineTimer = C4:AddTimer(COMMAND_DEADLINE, "SECONDS", false)
	if gWsConnected and gWsHandshakeDone and gWsAuthorized then
		SendNextCommand()
		return
	end
	if not IsLoggedIn() then
		LoginThen("commands")
		return
	end
	ConnectWebSocket()
end

function ConnectWebSocket()
	local serial = GetSelectedSerial()
	if serial == nil then
		return
	end
	gWsSerial = serial
	if gWsConnected and gWsHandshakeDone then
		gWsAuthorized = false
		SendAuthorize(serial)
		return
	end
	if gWsConnected then
		return -- handshake in progress
	end
	SetStatusText(gBusyText or "Connecting...")
	C4:NetConnect(NET_BINDING, WS_PORT)
	ArmStepTimer(COMMAND_ACK_TIMEOUT * 2) -- overall guard for connect + authorize
end

function ArmStepTimer(seconds)
	gStepTimerId = StopTimer(gStepTimerId)
	gStepTimerId = C4:AddTimer(seconds, "SECONDS", false)
end

function SendNextCommand()
	local cmd = table.remove(gCmdQueue, 1)
	if cmd == nil then
		FinishCommands()
		return
	end
	gInFlight = cmd
	SendWsMessage(json.encode({
		action = cmd.action,
		version = 1,
		namespace = "vr",
		payload = {
			state = { desired = { equipment = { robot = cmd.desired } } },
			clientToken = MakeClientToken(),
		},
		service = "StateController",
		target = gWsSerial,
	}))
	DebugPrint("sent " .. cmd.action .. " " .. json.encode(cmd.desired))
	ArmStepTimer(cmd.confirmKey ~= nil and COMMAND_ACK_TIMEOUT or UNCONFIRMED_STEP_DELAY)
end

-- confirmed=true: the cloud echoed the command. false: the step timer
-- expired (either no echo expected, or the echo never came).
function OnCommandStepDone(confirmed)
	gStepTimerId = StopTimer(gStepTimerId)
	if gInFlight == nil then
		-- timed out before authorization completed
		if not gWsAuthorized and #gCmdQueue > 0 then
			AbortCommands(OFFLINE_TEXT, true)
		end
		return
	end
	if not confirmed and gInFlight.confirmKey ~= nil then
		DebugPrint("no confirmation for " .. gInFlight.action)
		gLastError = "Command sent but not confirmed - the robot may be offline"
		gLastErrorIsOffline = true
	end
	gInFlight = nil
	SendNextCommand()
end

-- Stops everything in progress and tells the user why.
function AbortCommands(text, offline)
	DebugPrint("command aborted: " .. tostring(text))
	gCmdQueue = {}
	gInFlight = nil
	gBusyText = nil
	gStepTimerId = StopTimer(gStepTimerId)
	gCmdDeadlineTimer = StopTimer(gCmdDeadlineTimer)
	CloseWebSocket()
	gLastErrorIsOffline = offline == true
	ReportProblem(text)
	PublishStatus(true)
end

function FinishCommands()
	gCmdDeadlineTimer = StopTimer(gCmdDeadlineTimer)
	gBusyText = nil
	CloseWebSocket()
	if gLastError ~= nil then
		SetStatusText("Error: " .. gLastError)
	end
	PublishStatus(true)
	gPostCmdTimerId = StopTimer(gPostCmdTimerId)
	gPostCmdTimerId = C4:AddTimer(POST_COMMAND_POLL_DELAY, "SECONDS", false)
end

-- ===================== WebSocket session =====================

function OnConnectionStatusChanged(idBinding, nPort, strStatus)
	if idBinding ~= NET_BINDING then
		return
	end
	DebugPrint("websocket connection " .. tostring(strStatus))
	gWsConnected = (strStatus == "ONLINE")
	gWsHandshakeDone = false
	gWsAuthorized = false
	gWsFragment = nil
	gWsBuffer = ""
	if gWsConnected then
		SendWsHandshake()
	elseif gInFlight ~= nil or #gCmdQueue > 0 then
		AbortCommands("Connection to iAquaLink closed before the command finished")
	end
end

function SendWsHandshake()
	local keyBytes = ""
	for _ = 1, 16 do
		keyBytes = keyBytes .. string.char(math.random(0, 255))
	end
	gWsKey = C4:Base64Encode(keyBytes)
	local req = table.concat({
		"GET " .. WS_PATH .. " HTTP/1.1",
		"Host: " .. WS_HOST,
		"Upgrade: websocket",
		"Connection: Upgrade",
		"Sec-WebSocket-Key: " .. gWsKey,
		"Sec-WebSocket-Version: 13",
		"Authorization: Bearer " .. tostring(gIdToken),
		"User-Agent: " .. USER_AGENT,
	}, "\r\n") .. "\r\n\r\n"
	C4:SendToNetwork(NET_BINDING, WS_PORT, req)
end

function ReceivedFromNetwork(idBinding, nPort, strData)
	if idBinding ~= NET_BINDING then
		return
	end
	gWsBuffer = gWsBuffer .. strData
	if not gWsHandshakeDone then
		ParseHandshakeResponse()
	else
		ParseWsFrames()
	end
end

function ParseHandshakeResponse()
	local headerEnd = string.find(gWsBuffer, "\r\n\r\n", 1, true)
	if headerEnd == nil then
		return
	end
	local headerBlock = string.sub(gWsBuffer, 1, headerEnd - 1)
	gWsBuffer = string.sub(gWsBuffer, headerEnd + 4)

	local acceptKey = nil
	for line in string.gmatch(headerBlock, "([^\r\n]+)") do
		local k, v = string.match(line, "^([%w%-]+):%s*(.+)$")
		if k ~= nil and string.lower(k) == "sec-websocket-accept" then
			acceptKey = Trim(v)
		end
	end
	local expected = C4:Hash("sha1", gWsKey .. "258EAFA5-E914-47DA-95CA-C5AB0DC85B11",
		{ ["return_encoding"] = "BASE64" })

	if acceptKey ~= nil and acceptKey == expected then
		gWsHandshakeDone = true
		gWsAuthorized = false
		SendAuthorize(gWsSerial)
		if string.len(gWsBuffer) > 0 then
			ParseWsFrames()
		end
	else
		DebugPrint("websocket handshake failed: " .. headerBlock)
		-- most often an expired session: log in fresh next time
		ForgetSession()
		AbortCommands("iAquaLink rejected the connection - try again")
	end
end

function SendAuthorize(serial)
	SendWsMessage(json.encode({
		action = "authorize",
		version = 1,
		namespace = "authorization",
		payload = { userId = gUserId },
		service = "Authorization",
		target = serial,
	}))
end

function MakeClientToken()
	local chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
	local function rand22()
		local out = {}
		for _ = 1, 22 do
			local n = math.random(1, string.len(chars))
			out[#out + 1] = string.sub(chars, n, n)
		end
		return table.concat(out)
	end
	return tostring(gUserId) .. "|" .. rand22() .. "|" .. rand22()
end

function CloseWebSocket()
	gStepTimerId = StopTimer(gStepTimerId)
	if gWsConnected then
		local mask = { math.random(0, 255), math.random(0, 255), math.random(0, 255), math.random(0, 255) }
		C4:SendToNetwork(NET_BINDING, WS_PORT,
			string.char(0x88, 0x80, mask[1], mask[2], mask[3], mask[4]))
		C4:NetDisconnect(NET_BINDING, WS_PORT)
	end
	gWsConnected = false
	gWsHandshakeDone = false
	gWsAuthorized = false
	gWsFragment = nil
	gWsBuffer = ""
	gInFlight = nil
end

-- Pulls equipment.robot out of the shapes the socket uses for reports:
--   payload.robot.state.reported.equipment.robot   (reply to authorize)
--   payload.state.reported.equipment.robot         (state updates)
-- Returns the whole reported/desired block (aws + equipment).
function ExtractBlock(payload, which)
	if type(payload) ~= "table" then
		return nil
	end
	local state = payload.state
	if type(payload.robot) == "table" and type(payload.robot.state) == "table" then
		state = payload.robot.state
	end
	local block = type(state) == "table" and state[which]
	return type(block) == "table" and block or nil
end

function ExtractReported(payload, which)
	local block = ExtractBlock(payload, which)
	if block ~= nil and type(block.equipment) == "table" and type(block.equipment.robot) == "table" then
		return block.equipment.robot
	end
	return nil
end

function OnWsMessage(strData)
	DebugPrint("ws message: " .. string.sub(strData, 1, 300))
	local msg = json.decode(strData)
	if type(msg) ~= "table" or msg.target ~= gWsSerial then
		return
	end

	local reported = ExtractBlock(msg.payload, "reported")
	if reported ~= nil then
		ApplyReportedBlock(reported)
	end

	if not gWsAuthorized then
		if msg.payload ~= nil then
			gWsAuthorized = true
			gStepTimerId = StopTimer(gStepTimerId)
			-- The cloud accepts commands for an offline robot (it only
			-- records them as "desired"), so check the robot's own
			-- connection before sending anything.
			if RobotOnline() == false then
				AbortCommands(OFFLINE_REPORTED_TEXT, true)
				return
			end
			SendNextCommand()
		end
		return
	end

	local desired = ExtractReported(msg.payload, "desired")
	if gInFlight ~= nil and gInFlight.confirmKey ~= nil and desired ~= nil
		and desired[gInFlight.confirmKey] == gInFlight.confirmValue then
		-- optimistic local update so the UI reflects the change now
		gStatus[gInFlight.confirmKey] = gInFlight.confirmValue
		DebugPrint("confirmed " .. gInFlight.action)
		OnCommandStepDone(true)
	end
end

-- ===================== Minimal RFC 6455 client framing =====================
-- Client->server frames must be masked; server->client frames are not.
--
-- Portable bitwise helpers: some Control4 drivers run under plain PUC Lua
-- (no "bit" library, which is a LuaJIT-only feature) rather than LuaJIT,
-- so these avoid depending on a global "bit" table that may not exist.

function BAnd(a, b)
	local result, bitval = 0, 1
	while a > 0 and b > 0 do
		if a % 2 == 1 and b % 2 == 1 then
			result = result + bitval
		end
		a = math.floor(a / 2)
		b = math.floor(b / 2)
		bitval = bitval * 2
	end
	return result
end

function BOr(a, b)
	local result, bitval = 0, 1
	while a > 0 or b > 0 do
		if a % 2 == 1 or b % 2 == 1 then
			result = result + bitval
		end
		a = math.floor(a / 2)
		b = math.floor(b / 2)
		bitval = bitval * 2
	end
	return result
end

function BXor(a, b)
	local result, bitval = 0, 1
	while a > 0 or b > 0 do
		if (a % 2 == 1) ~= (b % 2 == 1) then
			result = result + bitval
		end
		a = math.floor(a / 2)
		b = math.floor(b / 2)
		bitval = bitval * 2
	end
	return result
end

local Unpack = table.unpack or unpack

function MaskData(s, mask)
	local out = {}
	local mlen = #mask
	for i = 1, string.len(s) do
		local b = string.byte(s, i)
		local m = mask[((i - 1) % mlen) + 1]
		table.insert(out, string.char(BXor(b, m)))
	end
	return table.concat(out)
end

function SendWsMessage(strPayload)
	local len = string.len(strPayload)
	local pkt = {}

	if len <= 125 then
		table.insert(pkt, string.char(0x81, BOr(len, 0x80)))
	elseif len <= 65535 then
		table.insert(pkt, string.char(0x81, BOr(126, 0x80),
			math.floor(len / 256) % 256, len % 256))
	else
		local bytes = {}
		local remaining = len
		for i = 8, 1, -1 do
			bytes[i] = remaining % 256
			remaining = math.floor(remaining / 256)
		end
		table.insert(pkt, string.char(0x81, BOr(127, 0x80)))
		table.insert(pkt, string.char(Unpack(bytes)))
	end

	local mask = { math.random(0, 255), math.random(0, 255), math.random(0, 255), math.random(0, 255) }
	table.insert(pkt, string.char(mask[1], mask[2], mask[3], mask[4]))
	table.insert(pkt, MaskData(strPayload, mask))

	C4:SendToNetwork(NET_BINDING, WS_PORT, table.concat(pkt))
end

function SendPong(payload)
	payload = payload or ""
	local mask = { math.random(0, 255), math.random(0, 255), math.random(0, 255), math.random(0, 255) }
	local header = string.char(0x8A, BOr(string.len(payload), 0x80))
	local pkt = header .. string.char(mask[1], mask[2], mask[3], mask[4]) .. MaskData(payload, mask)
	C4:SendToNetwork(NET_BINDING, WS_PORT, pkt)
end

function ParseWsFrames()
	local ok, err = pcall(ParseWsFramesInner)
	if not ok then
		DebugPrint("Pool Robot: ParseWsFrames ERROR: " .. tostring(err))
	end
end

function ParseWsFramesInner()
	while true do
		local buflen = string.len(gWsBuffer)
		DebugPrint("Pool Robot: ParseWsFrames buflen=" .. tostring(buflen))
		if buflen < 2 then
			return
		end

		local b1 = string.byte(gWsBuffer, 1)
		local b2 = string.byte(gWsBuffer, 2)
		local final = BAnd(b1, 0x80) == 0x80
		local opcode = BAnd(b1, 0x0F)
		local masked = BAnd(b2, 0x80) == 0x80
		local lenField = BAnd(b2, 0x7F)

		local headerLen = 2
		local payloadLen = lenField

		if lenField == 126 then
			if buflen < 4 then return end
			payloadLen = string.byte(gWsBuffer, 3) * 256 + string.byte(gWsBuffer, 4)
			headerLen = 4
		elseif lenField == 127 then
			if buflen < 10 then return end
			payloadLen = 0
			for i = 3, 10 do
				payloadLen = payloadLen * 256 + string.byte(gWsBuffer, i)
			end
			headerLen = 10
		end

		local maskBytes = nil
		if masked then
			if buflen < headerLen + 4 then return end
			maskBytes = {
				string.byte(gWsBuffer, headerLen + 1),
				string.byte(gWsBuffer, headerLen + 2),
				string.byte(gWsBuffer, headerLen + 3),
				string.byte(gWsBuffer, headerLen + 4),
			}
			headerLen = headerLen + 4
		end

		DebugPrint("Pool Robot: frame final=" .. tostring(final) ..
			" opcode=" .. tostring(opcode) ..
			" masked=" .. tostring(masked) ..
			" payloadLen=" .. tostring(payloadLen) ..
			" headerLen=" .. tostring(headerLen) ..
			" have=" .. tostring(buflen))

		if buflen < headerLen + payloadLen then
			return -- wait for the rest of this frame
		end

		local payload = string.sub(gWsBuffer, headerLen + 1, headerLen + payloadLen)
		if masked and maskBytes ~= nil then
			payload = MaskData(payload, maskBytes)
		end

		gWsBuffer = string.sub(gWsBuffer, headerLen + payloadLen + 1)

		if opcode == 0x08 then
			C4:UpdateProperty("Status", "Closed by server")
		elseif opcode == 0x09 then
			SendPong(payload)
		elseif opcode == 0x00 then
			-- continuation frame: append to whatever fragment is in progress
			gWsFragment = (gWsFragment or "") .. payload
		elseif opcode == 0x01 or opcode == 0x02 then
			-- first frame of a (possibly fragmented) text/binary message
			gWsFragment = payload
		end

		if final and (opcode == 0x00 or opcode == 0x01 or opcode == 0x02) then
			local fullMessage = gWsFragment
			gWsFragment = nil
			if fullMessage ~= nil then
				OnWsMessage(fullMessage)
			end
		end
		-- loop again in case another full frame is already buffered
	end
end
