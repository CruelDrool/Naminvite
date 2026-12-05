local addonName = ...
local addon = LibStub("AceAddon-3.0"):NewAddon(addonName, "AceConsole-3.0", "AceEvent-3.0", "AceHook-3.0")
local L = LibStub("AceLocale-3.0"):GetLocale(addonName, false)
-- _G[addonName] = addon -- uncomment for debugging purposes

local LDB = LibStub("LibDataBroker-1.1", true)
local LDBIcon = LibStub("LibDBIcon-1.0", true)
local MAX_PLAYER_LEVEL = GetMaxLevelForExpansionLevel(GetExpansionLevel())

local defaults = {
	profile = {
		enabled = true,
		-- keyword = L["invite"],
		keywords = {
			L["invite"],
			L["inv"],
		},
		caseSensitive = false,
		removeKeyword = L["remove"],
		checkLevel = false,
		minLevel = 1,
		maxLevel = MAX_PLAYER_LEVEL,
		retryInterval = 10,
		guildOnly = true,
		friendsAllowed = true,
		BNetWhispers = true,
		autoConvertToRaid = true,
		autoConvertThreshold = 5,
		autoConvertOnlyOverFive = true,
		limitGroupSize = false,
		groupSize = 5,
		autoJoin = true,
		minimapIcon = {
			showInCompartment = AddonCompartmentFrame ~= nil,
		}
	}
}

local MIN_RAID_LEVEL = 10
local invitesRemaining

-- local groupMembers
-- local inviteQueue = {}
local inviteQueue = {}

local INVITE_RESTRICTION_NO_GAME_ACCOUNTS = 0
local INVITE_RESTRICTION_CLIENT = 1
local INVITE_RESTRICTION_LEADER = 2
local INVITE_RESTRICTION_FACTION = 3
local INVITE_RESTRICTION_REALM = 4
local INVITE_RESTRICTION_INFO = 5
local INVITE_RESTRICTION_WOW_PROJECT_ID = 6
local INVITE_RESTRICTION_WOW_PROJECT_MAINLINE = 7
local INVITE_RESTRICTION_WOW_PROJECT_CLASSIC = 8
local INVITE_RESTRICTION_NONE = 9
local INVITE_RESTRICTION_MOBILE = 10
local INVITE_RESTRICTION_REGION = 11
local INVITE_RESTRICTION_QUEST_SESSION = 12
local INVITE_RESTRICTION_GAME_MODE = 13

local CLASS_ID_TO_GAME_MODE = {
	[14] = Enum.GameMode.Plunderstorm,
	[15] = Enum.GameMode.WoWHack,
}

---@param gameAccountInfo BNetGameAccountInfo
---@return boolean
local function BNCanInviteByGameMode(gameAccountInfo)
	-- This lookup should be replaced with a separate field instead of relying on classID.
	local otherGameMode = CLASS_ID_TO_GAME_MODE[gameAccountInfo.classID]
	local activeGameMode = C_GameRules.GetActiveGameMode()

	if otherGameMode then
		-- If we're both in the same game mode, we can invite them.
		return otherGameMode == activeGameMode
	else
		-- If we're both in standard we can invite them.
		return activeGameMode == Enum.GameMode.Standard
	end
end

---@param gameAccountInfo BNetGameAccountInfo
---@return number restriction
local function BNGetInviteRestriction(gameAccountInfo)
	local currentPlayerFactionGroup = UnitFactionGroup("player")
	local currentPlayerRealmID = GetRealmID()
	local restriction = INVITE_RESTRICTION_NO_GAME_ACCOUNTS
	if gameAccountInfo.clientProgram == BNET_CLIENT_WOW then
		if gameAccountInfo.wowProjectID ~= WOW_PROJECT_ID then
			if gameAccountInfo.wowProjectID == WOW_PROJECT_CLASSIC then
				restriction = max(INVITE_RESTRICTION_WOW_PROJECT_CLASSIC, restriction)
			elseif gameAccountInfo.wowProjectID == WOW_PROJECT_MAINLINE then
				restriction = max(INVITE_RESTRICTION_WOW_PROJECT_MAINLINE, restriction)
			else
				restriction = max(INVITE_RESTRICTION_WOW_PROJECT_ID, restriction)
			end

		-- Party info isn't available in the front end yet.
		elseif C_PartyInfo and ((not C_PartyInfo.CanFormCrossFactionParties() or C_QuestSession.Exists()) and gameAccountInfo.factionName ~= currentPlayerFactionGroup) then
			if C_QuestSession.Exists() then
				restriction = max(INVITE_RESTRICTION_QUEST_SESSION, restriction)
			elseif not C_PartyInfo.CanFormCrossFactionParties() then
				restriction = max(INVITE_RESTRICTION_FACTION, restriction)
			end
		elseif gameAccountInfo.realmID == 0 then
			restriction = max(INVITE_RESTRICTION_INFO, restriction)
		elseif gameAccountInfo.wowProjectID == WOW_PROJECT_CLASSIC and gameAccountInfo.realmID ~= currentPlayerRealmID then
			restriction = max(INVITE_RESTRICTION_REALM, restriction)
		elseif not gameAccountInfo.isInCurrentRegion then
			restriction = INVITE_RESTRICTION_REGION
		elseif not BNCanInviteByGameMode(gameAccountInfo) then
			restriction = INVITE_RESTRICTION_GAME_MODE
		else
			-- there is at lease 1 game account that can be invited
			restriction = INVITE_RESTRICTION_NONE
		end
	else
		restriction = max(INVITE_RESTRICTION_CLIENT, restriction)
	end

	return restriction
end


local function PlayerIsInParty(guid)
	local unit = IsInRaid() and 'raid' or 'party'
	for i=1, GetNumGroupMembers() do
		if UnitGUID(unit..i) == guid then
			return true
		end
	end

	return false
end

local function PlayerIsFriend(guid)
	if not guid then return false end

	local numFriends, numFriendsOnline = C_FriendList.GetNumFriends(), C_FriendList.GetNumOnlineFriends()

	if numFriends > 0 and numFriendsOnline > 0 then
		for i = 1, numFriends do
			local info = C_FriendList.GetFriendInfoByIndex(i)
			if info.guid == guid then
				return true
			end
		end
	end

	numFriends, numFriendsOnline = BNGetNumFriends()

	if numFriends > 0 and numFriendsOnline > 0 then
		for i = 1, numFriends do
			local numGameAccounts = C_BattleNet.GetFriendNumGameAccounts(i)
			if numGameAccounts > 0 then
				for j = 1, numGameAccounts do
					local gameAccountInfo = C_BattleNet.GetFriendGameAccountInfo(i, j)
					if gameAccountInfo and gameAccountInfo.playerGuid == guid then
						return true
					end
				end
			end
		end
	end

	return false
end

-- Just in-case Blizzard change their minds. It happens!
local IsGuildMember = _G.IsGuildMember or function(guid)
	if not guid then return false end
	for i=1, GetNumGuildMembers() do
		local memberGUID = select(17, GetGuildRosterInfo(i))
		if memberGUID and memberGUID == guid then
			return true
		end
	end

	return false
end

function MatchKeywords(text)
	if not addon.db.profile.caseSensitive then
		text = string.lower(text)
	end
	local replace = {
		"%%",
		"%(",
		"%)",
		"%.",
		"%+",
		"%-",
		"%*",
		"%[",
		"%^",
		"%?",
		"%$",
	}
	for _,v in ipairs(addon.db.profile.keywords) do
		for _, i in ipairs(replace) do
			v=v:gsub(i,"%%"..i)
		end
		if (string.find(text, "^"..v.."$")) then
			return true
		end
	end
	return false
end

---@class Queue
local Queue = {}

function Queue.GetQueueSize()
	return #inviteQueue
end

function Queue.RemoveFromQueue(player)
	for k,v in ipairs(inviteQueue) do
		if v[1] == player then
			table.remove(inviteQueue,k)
		end
	end
end

function Queue.BNremoveFromQueue(presenceID)
	for k,v in ipairs(inviteQueue) do
		if v[6] == presenceID then
			table.remove(inviteQueue,k)
		end
	end
end

function Queue.IsInQueue(player)
	for k,v in ipairs(inviteQueue) do
		if v[1] == player then
			return true, v[2], k
		end
	end
	return false, false, nil
end

function Queue.BNisInQueue(presenceID)
	for k,v in ipairs(inviteQueue) do
		if v[6] == presenceID then
			return true, v[2], k
		end
	end
	return false, false, nil
end

function Queue.AddToQueue(player,toonID,presenceID)
	if not Queue.IsInQueue(player) then
		-- table.insert(inviteQueue,Queue.GetQueueSize()+1,{player,false,0,0,toonID,presenceID})
		table.insert(inviteQueue,{player,false,0,0,toonID,presenceID})
	end
end

function Queue.SpotInQueue(player)
	for k,v in ipairs(inviteQueue) do
		if v[1] == player then
			return k
		end
	end
end

function Queue.BNspotInQueue(presenceID)
	for k,v in ipairs(inviteQueue) do
		if v[6] == presenceID then
			return k
		end
	end
end

function Queue.RetryInvite(player)
	for _,v in ipairs(inviteQueue) do
		if v[1] == player then
			v[4] = math.floor(GetTime())+addon.db.profile.retryInterval
			return
		end
	end
end

function Queue.SetTimeOut(player)
	for _,v in ipairs(inviteQueue) do
		if v[1] == player then
			v[3] = GetTime()+60
			return
		end
	end
end

function Queue.ClearQueue()
	wipe(inviteQueue)
end

local function ChatSystemMessage(message)
	local color = ChatTypeInfo["SYSTEM"]
	for i = 1, NUM_CHAT_WINDOWS do
		local chatframe = _G["ChatFrame"..i]
		for _,v in ipairs(chatframe.messageTypeList) do
			if v == "SYSTEM" then
				chatframe:AddMessage(message,color.r,color.g,color.b)
				break
			end
		end
	end
end

local function GroupMembers(reversed, forceParty)
	local unit  = (not forceParty and IsInRaid()) and 'raid' or 'party'
	local numGroupMembers = (forceParty or not IsInRaid()) and GetNumSubgroupMembers() or GetNumGroupMembers()
	local i = reversed and numGroupMembers or (unit == 'party' and 0 or 1)
	return function()
		local ret
		if i == 0 and unit == 'party' then
			ret = 'player'
		elseif i <= numGroupMembers and i > 0 then
			ret = unit .. i
		end
		i = i + (reversed and -1 or 1)
		return ret
	end
end

local function ForceConvertToRaid()
	if UnitLevel("player") < MIN_RAID_LEVEL then return end
	local units = {}
	for i = 1, GetNumSubgroupMembers() do
		local unit = "party"..i
		local level = UnitLevel(unit)
		if level < MIN_RAID_LEVEL then
			table.insert(units, unit)
		end
	end

	if #units == GetNumSubgroupMembers() then return end

	for _, unit in ipairs(units) do
		UninviteUnit(unit)
	end

	C_PartyInfo.ConvertToRaid()
end

local function CanConvertToRaid()
	for unit in GroupMembers() do
		if UnitLevel(unit) < MIN_RAID_LEVEL then
			return false
		end
	end

	return true
end

local function AttemptConvertToRaid()
	local p = {}

	for unit in GroupMembers() do
		local level = UnitLevel(unit)
		if level < MIN_RAID_LEVEL then
			local classFileName = select(2,UnitClass(unit))
			local name = C_ClassColor.GetClassColor(classFileName):WrapTextInColorCode(UnitName(unit))
			table.insert(p, ("%s (%d)"):format(name, level))
		end
	end

	if #p > 0 then
		local message = L["Invitations paused."]
		if #p == 1 then
			message = ("%s %s"):format(message, L["The following player is too low level for raid: %s"]:format(p[1]))
		else
			message = ("%s %s"):format(message, L["The following players are too low level for raid: %s"]:format(table.concat(p,", ")))
		end

		ChatSystemMessage(message)

	else
		C_PartyInfo.ConvertToRaid()
	end
end

local prevInvFromQueueRun = GetTime()

local function invFromQueue(self, elapsed)
	if not addon.db.profile.enabled then return end
	local now = GetTime()
	if not (prevInvFromQueueRun < now - 1) then return end
	prevInvFromQueueRun = now
	-- if Queue.GetQueueSize() == 0 then return end
	local db = addon.db.profile or {}
	local groupSize = db.groupSize
	local autoConvertThreshold = db.autoConvertThreshold

	if not db.limitGroupSize then
		if IsInRaid() then
			groupSize = 40
		else
			groupSize = 5
		end
	end

	if db.autoConvertOnlyOverFive then
		autoConvertThreshold = 5
	end

	local invitedPlayers = 0
	for _,v in ipairs(inviteQueue) do
		if v[2] and now >= v[3] then
			Queue.RemoveFromQueue(v[1])
		end

		if v[2] then
			invitedPlayers = invitedPlayers + 1
		end
	end

	if GetNumGroupMembers() == 0 then
		invitesRemaining = groupSize - 1 - invitedPlayers
	elseif GetNumGroupMembers() >= 2 then
		invitesRemaining = groupSize - GetNumGroupMembers() - invitedPlayers
	end

	addon:UpdateDisplay()

	-- if db.autoConvertToRaid and db.limitGroupSize and UnitIsGroupLeader("player") and not IsInRaid() and not HasLFGRestrictions() and (GetNumGroupMembers() + invitedPlayers >= autoConvertThreshold and groupSize > autoConvertThreshold) then
	-- if db.autoConvertToRaid and db.limitGroupSize and UnitIsGroupLeader("player") and not IsInRaid() and not HasLFGRestrictions() and (GetNumGroupMembers() + Queue.GetQueueSize() >= autoConvertThreshold and groupSize > autoConvertThreshold) then
	if db.autoConvertToRaid and db.limitGroupSize and UnitIsGroupLeader("player") and not IsInRaid() and not HasLFGRestrictions() and (GetNumGroupMembers() + Queue.GetQueueSize() > autoConvertThreshold and groupSize > autoConvertThreshold) then
		-- C_PartyInfo.ConvertToRaid()
		-- Stop inviting until it's a raid. Check if you can convert (check for those under level 10).
		-- Send out a whisper to the unlucky sod that doesn't get an invite until the it's a raid?
		if not self.pause then
			AttemptConvertToRaid()
			self.pause = true
		end
		-- Let the the function for GROUP_ROSTER_UPDATE determine if we can convert to a raid.
	elseif self.pause then
		self.pause = false
	end

	if self.pause then
		local lastAdded = Queue.GetQueueSize()
		if lastAdded > 0 and lastAdded ~= self.lastAdded then
			local user = inviteQueue[lastAdded]
			if user[6] then
				local presenceID = user[6]
				
				C_BattleNet.SendWhisper(presenceID,string.format(L["You are #%s in the queue."],Queue.BNspotInQueue(presenceID)).." "..string.format(L["Whisper '%s' to be removed."],db.removeKeyword))
			else
				local player = user[1]
				C_ChatInfo.SendChatMessage(string.format(L["You are #%s in the queue."],Queue.SpotInQueue(player)).." "..string.format(L["Whisper '%s' to be removed."],db.removeKeyword), "WHISPER", nil, player)			
			end
			self.lastAdded = lastAdded
		end
	end

	if not self.pause then
		for _,v in ipairs(inviteQueue) do
			--[[
			Player: v[1]
			Invited: v[2]
			Time Out: v[3]
			Retry time: v[4]
			Toon ID: v[5]
			Presence ID: v[6]
			--]]
			-- if v[2] and GetTime() >= v[3] then
				-- Queue.RemoveFromQueue(v[1])
			-- end

			if v[2] and math.floor(GetTime()) == v[4] then
				v[4] = 1
				v[2] = false
			end

			if not v[2] and invitesRemaining > 0 then
				if v[5] then -- BNetWhispers
					C_BattleNet.InviteFriend(v[5])
				else
					C_PartyInfo.InviteUnit(v[1])
				end
				v[2] = true

				if v[4] == 0 then
					v[3] = GetTime()+60
				end
				break
			end
		end
	end
end

function addon:UpdateDisplay()

end

function addon:OnInitialize()
	self.db = LibStub("AceDB-3.0"):New(addonName.."DB", defaults)

	self.db.RegisterCallback(self, "OnProfileChanged", "UpdateConfigs")
	self.db.RegisterCallback(self, "OnProfileCopied", "UpdateConfigs")
	self.db.RegisterCallback(self, "OnProfileReset", "UpdateConfigs")

	self:SetupOptions()
	self.OnUpdate = CreateFrame("Frame")
	self.OnUpdate.pause = false
	self.OnUpdate:SetScript("OnUpdate",invFromQueue)
	-- groupMembers = GetNumGroupMembers()

	if LDB then
		self.LDBObj = LibStub("LibDataBroker-1.1"):NewDataObject(addonName, {
			-- type = "launcher",
			type = "data source",
			-- label = addonName,

			text = "0",
			OnClick = function(_, msg)
				if msg == "RightButton" then
					if LibStub("AceConfigDialog-3.0").OpenFrames[addonName] then
						-- PlaySound("GAMEGENERICBUTTONPRESS")
						PlaySound(624)
						LibStub("AceConfigDialog-3.0"):Close(addonName)
					else
						-- PlaySound("GAMEDIALOGOPEN")
						PlaySound(88)
						LibStub("AceConfigDialog-3.0"):Open(addonName)
					end
				end
			end,
			icon = C_AddOns.GetAddOnMetadata(addonName, "IconTexture"),
			OnTooltipShow = function(tooltip)
				if not tooltip or not tooltip.AddLine then return end
				tooltip:AddLine(addonName)
				tooltip:AddLine(L["|cffffff00Right-click|r to open the options menu"])
			end,
		})

		if LDBIcon then
			LDBIcon:Register(addonName, self.LDBObj, self.db.profile.minimapIcon)
		end

		hooksecurefunc(addon,"UpdateDisplay", function()
			self.LDBObj.text = tostring(Queue.GetQueueSize())
		end)
	end

end

local function filterIncoming(self, event, msg)
	if not addon.db.profile.enabled then return false end
	-- if addon.db.profile.guildOnly then return false end
	local db = addon.db.profile
	-- if (string.find(string.lower(msg), "^"..db.keyword.."$")) then
		-- return true
	-- end
	return MatchKeywords(msg)
end

function addon:OnEnable()
	self:RegisterEvent("CHAT_MSG_WHISPER")
	self:RegisterEvent("CHAT_MSG_BN_WHISPER")
	self:RegisterEvent("GROUP_ROSTER_UPDATE")
	self:RegisterEvent("CHAT_MSG_SYSTEM")
	self:RegisterEvent("PARTY_INVITE_REQUEST")

	ChatFrame_AddMessageEventFilter("CHAT_MSG_WHISPER", filterIncoming)
	ChatFrame_AddMessageEventFilter("CHAT_MSG_BN_WHISPER", filterIncoming)
	if LDB and LDBIcon then
		LDBIcon:Refresh(addonName, addon.db.profile.minimapIcon)
	end
end

function addon:UpdateConfigs()
	if LDB and LDBIcon then
		LDBIcon:Refresh(addonName, addon.db.profile.minimapIcon)
	end
	LibStub("AceConfigRegistry-3.0"):NotifyChange(addonName)
end

function addon:SetupOptions()

	self.Options.plugins.profiles = { profiles = LibStub("AceDBOptions-3.0"):GetOptionsTable(self.db) }
	self.Options.name = addonName
	LibStub("AceConfigRegistry-3.0"):RegisterOptionsTable(addonName, self.Options)
	-- LibStub("AceConfigDialog-3.0"):AddToBlizOptions(addonName, addonName)
end



addon.Options = {
	childGroups = "tree",
	type = "group",
	plugins = {},
	args = {
		enabled = {
			order = 1,
			type = "toggle",
			name = L["Enabled"],
			desc = L["Enable autoinvite"],
			get = function() return addon.db.profile.enabled end,
			set = function(info, value) addon.db.profile.enabled = value; end,
		},
		minimapIcon = {
			order = 2,
			type = "toggle",
			name = L["Minimap Icon"],
			desc = L["Show a Icon to open the config at the Minimap"],
			get = function() return not addon.db.profile.minimapIcon.hide end,
			set = function(info, value) addon.db.profile.minimapIcon.hide = not value; LDBIcon[value and "Show" or "Hide"](LDBIcon, addonName) end,
			disabled = not (_G["LDBTitan"] or AddonCompartmentFrame),
		},
		general = {
			order = 3,
			type = "group",
			name = L["General"],
			args = {
				-- intro = {
					-- order = 1,
					-- type = "description",
					-- name = L["Addon to auto invite people when they whisper a predetermined keyword."],
				-- },

				invite = {
					order = 3,
					type = "group",
					name = L["Invite Options"],
					guiInline = true,
					args = {
						-- keyword = {
							-- order = 1,
							-- type = "input",
							-- name = L["Keyword"],
							-- -- desc = L[""],
							-- get = function() return addon.db.profile.keyword end,
							-- set = function(info, value) addon.db.profile.keyword = value end,
							-- -- dialogControl = "NumberEditBox",
						-- },
						keywords = {
							order = 1,
							type = "input",
							width = "double",
							name = L["Keywords"],
							desc = L["Seperated by comma."],
							get = function()
								if #addon.db.profile.keywords == 1 then
									return addon.db.profile.keywords[1]
								else
									return table.concat(addon.db.profile.keywords,",")
								end
							end,
							set = function(info, value)
								if value == "" then value = L["invite"]..","..L["inv"]; end
								-- Clear the keywords table.
								addon.db.profile.keywords = {}
								-- Remove any empty space.
								value = value:gsub(" ","")
								-- Replace the commas with empty space for string.gmatch.
								value = value:gsub(","," ")
								-- Insert new values into the keywords table.
								for i in string.gmatch(value,"%S+") do
									table.insert(addon.db.profile.keywords,i)
								end

							end,
						},
						spacer1 = {
							order = 2,
							width = "full",
							type = "description",
							name = "",
						},
						casesensitive = {
							order = 3,
							type = "toggle",
							width = "full",
							name = L["Case-sensitive"],
							-- desc = "",
							get = function() return addon.db.profile.caseSensitive end,
							set = function(info, value) addon.db.profile.caseSensitive = value; end,
						},
						BNetWhispers = {
							order = 4,
							type = "toggle",
							width = "full",
							name = L["Battle.net Whispers"],
							desc = L["Allow invites from Battle.net Whispers."],
							get = function() return addon.db.profile.BNetWhispers end,
							set = function(info, value) addon.db.profile.BNetWhispers = value; end,
						},
						guild = {
							order = 5,
							type = "toggle",
							width = "full",
							name = L["Guild only invites"],
							-- desc = "",
							get = function() return addon.db.profile.guildOnly end,
							set = function(info, value) addon.db.profile.guildOnly = value; end,
						},
						friends = {
							order = 6,
							type = "toggle",
							width = "full",
							name = L["Allow friends"],
							desc = L["Allow those on your Friends List to be invited when Guild only invites are enabled."],
							get = function() return addon.db.profile.friendsAllowed end,
							set = function(info, value) addon.db.profile.friendsAllowed = value; end,
							disabled = function() return not addon.db.profile.guildOnly end
						},
						limitgroupsize = {
							order = 7,
							type = "toggle",
							width = "full",
							name = L["Limit group size"],
							desc = L["Set the maximum size of your group"],
							get = function() return addon.db.profile.limitGroupSize end,
							set = function(info, value) addon.db.profile.limitGroupSize = value; end,
						},
						groupsize = {
							order = 8,
							name = L["Group size"],
							desc = L["Maximum number of people in a group."],
							type = "range",
							min = 2, max = 40, step = 1,
							get = function() return addon.db.profile.groupSize end,
							set = function(info, value) addon.db.profile.groupSize = value end,
							disabled = function() return not addon.db.profile.limitGroupSize end,
						},
						spacer4 = {
							order = 9,
							type = "description",
							name = "",
							width = "full",
						},
						autoconvert = {
							order = 10,
							type = "toggle",
							width = "full",
							name = L["Auto convert to raid"],
							get = function() return addon.db.profile.autoConvertToRaid end,
							set = function(info, value) addon.db.profile.autoConvertToRaid = value; end,
							disabled = function() return not addon.db.profile.limitGroupSize end,
						},
						autoconvertonlyoverfive = {
							order = 11,
							type = "toggle",
							width = "full",
							name = L["Only if group size is over 5"],
							desc = L["Will ignore the setting for threshold."],
							get = function() return addon.db.profile.autoConvertOnlyOverFive end,
							set = function(info, value) addon.db.profile.autoConvertOnlyOverFive = value; end,
							disabled = function() return not addon.db.profile.limitGroupSize or not addon.db.profile.autoConvertToRaid end,
						},

						threshold = {
							order = 12,
							name = L["Threshold for auto convert."],
							desc = L["If group size is larger than this threshold then the party will be converted into a raid."],
							type = "range",
							min = 1, max = 5, step = 1,
							get = function() return addon.db.profile.autoConvertThreshold end,
							set = function(info, value)
								addon.db.profile.autoConvertThreshold = value
							end,
							disabled = function() return not addon.db.profile.autoConvertToRaid or not addon.db.profile.limitGroupSize end,
						},
					},
				},
				level = {
					hidden = true,
					order = 4,
					type = "group",
					name = L["Level range"],
					guiInline = true,
					args = {
						checklevel = {
							order = 1,
							type = "toggle",
							width = "full",
							name = L["Check level"],
							desc = string.format(L["Check the level of the players whispering you for an invite. Recommened when you are attempting to make a raid (or you are already in one) to avoid attempted invites of players below level %s."],MIN_RAID_LEVEL),
							get = function() return addon.db.profile.checkLevel end,
							set = function(info, value) addon.db.profile.checkLevel = value; end,
						},
						minlevel = {
							order = 2,
							name = L["Minimum level"],
							desc = string.format(L["Require a minimum level in order to get invited. In a raid group this setting will be ignored if set below %s."],MIN_RAID_LEVEL),
							type = "range",
							min = 1, max = MAX_PLAYER_LEVEL, step = 1,
							get = function() return addon.db.profile.minLevel end,
							set = function(info, value)
								-- if value <= addon.db.profile.maxLevel then
									-- addon.db.profile.minLevel = value
								-- else
									-- addon.db.profile.minLevel = addon.db.profile.maxLevel
								-- end
								if value >= addon.db.profile.maxLevel then
									addon.db.profile.maxLevel = value
								end
								addon.db.profile.minLevel = value
							end,
							disabled = function() return not addon.db.profile.checkLevel end
						},
						spacer1 = {
							order = 3,
							width = "full",
							type = "description",
							name = "",
						},
						maxlevel = {
							order = 4,
							name = L["Maximum level"],
							desc = string.format(L["The maximum level a player can be. In a raid group this setting will be ignored if set below %s."],MIN_RAID_LEVEL),
							type = "range",
							min = 1, max = MAX_PLAYER_LEVEL, step = 1,
							get = function() return addon.db.profile.maxLevel end,
							set = function(info, value)
							-- addon.Options.args.general.args.level.args.minlevel.get()
								-- if value >= addon.db.profile.minLevel then
									-- addon.db.profile.maxLevel = value
								-- else
									-- addon.db.profile.maxLevel = addon.db.profile.minLevel
								-- end
								if value <= addon.db.profile.minLevel then
									addon.db.profile.minLevel = value
								end
								addon.db.profile.maxLevel = value
							end,
							disabled = function() return not addon.db.profile.checkLevel end
						},
					}
				},
				misc = {
					order = 5,
					type = "group",
					name = L["Miscellaneous"],
					-- guiInline = true,
					cmdInline = true,
					args = {
						autojoin = {
							order = 1,
							type = "toggle",
							name = L["Auto join"],
							desc = L["Auto accept group invitations from guild members and friends."],
							get = function() return addon.db.profile.autoJoin end,
							set = function(info, value) addon.db.profile.autoJoin = value; end,
						}
					}
				}
			}
		},
	}
}

function addon:CHAT_MSG_WHISPER(event, msg, playerName, languageName, channelName, playerName2, specialFlags, zoneChannelID, channelIndex, channelBaseName, languageID, lineID, guid, bnSenderID, isMobile, isSubtitle, hideSenderInLetterbox, supressRaidIcons)
	if not self.db.profile.enabled then return end

	if issecretvalue(msg) or issecretvalue(playerName) or issecretvalue(guid) then return end

	local db = self.db.profile or {}
	playerName = playerName:gsub("-"..GetNormalizedRealmName(),"")
	-- if (string.find(string.lower(msg), "^"..db.keyword.."$")) then
	if MatchKeywords(msg) then
		if PlayerIsInParty(guid) then
			C_ChatInfo.SendChatMessage(L["You are already in my group!"], "WHISPER", nil, playerName)
			return
		end

		local playerIsInQueue, invited, numberInQueue = Queue.IsInQueue(playerName)

		if playerIsInQueue then
			if not invited then
				C_ChatInfo.SendChatMessage(string.format(L["You are #%s in the queue."],numberInQueue).." "..string.format(L["Whisper '%s' to be removed."],db.removeKeyword), "WHISPER", nil, playerName)
			else
				C_ChatInfo.SendChatMessage(L["Accept the group invitation, please."], "WHISPER", nil, playerName)
			end

			return
		end

		local canInvitePlayers = UnitIsGroupLeader("player") or (UnitIsGroupAssistant("player") and IsInRaid()) or GetNumGroupMembers() == 0

		if not canInvitePlayers then return end

		local attemptInvite = true

		if db.guildOnly then
			attemptInvite = (IsInGuild() and IsGuildMember(guid)) or (db.friendsAllowed and PlayerIsFriend(guid))
		end

		if not attemptInvite then return end

		Queue.AddToQueue(playerName)

		if invitesRemaining <= 0 then
			local numInQueue = Queue.SpotInQueue(playerName)
			if self.OnUpdate.pause then
				self.OnUpdate.lastAdded = numInQueue
			end
			C_ChatInfo.SendChatMessage(string.format(L["The group is full but you have been added to the queue as #%s."], numInQueue).." "..string.format(L["Whisper '%s' to be removed."],db.removeKeyword), "WHISPER", nil, playerName)
		end
	elseif (string.find(string.lower(msg), "^"..db.removeKeyword.."$")) then
		if PlayerIsInParty(guid) then
			C_ChatInfo.SendChatMessage(L["Leave the group."], "WHISPER", nil, playerName)
			return
		end
		local playerIsInQueue, invited = Queue.IsInQueue(playerName)
		if playerIsInQueue then
			if not invited then
				Queue.RemoveFromQueue(playerName)
				C_ChatInfo.SendChatMessage(L["You have been removed from the queue."], "WHISPER", nil, playerName)
			else
				C_ChatInfo.SendChatMessage(L["Decline the group invitation."], "WHISPER", nil, playerName)
			end
		end
	end
end

function addon:CHAT_MSG_BN_WHISPER(_, msg, ...)
	if not self.db.profile.enabled then return end

	if issecretvalue(msg) then return end

	local db = self.db.profile or {}

	if not db.BNetWhispers then return end

	local presenceID = select(12, ...)

	if issecretvalue(presenceID) then return end

	if MatchKeywords(msg) then

		local playerIsInQueue, invited, numberInQueue = Queue.BNisInQueue(presenceID)
		if playerIsInQueue then
			if not invited then
				C_BattleNet.SendWhisper(presenceID,string.format(L["You are #%s in the queue."],numberInQueue).." "..string.format(L["Whisper '%s' to be removed."],db.removeKeyword))
			else
				C_BattleNet.SendWhisper(presenceID,L["Accept the group invitation, please."])
			end
			return
		end

		local canInvitePlayers = UnitIsGroupLeader("player") or (UnitIsGroupAssistant("player") and IsInRaid()) or GetNumGroupMembers() == 0

		if not canInvitePlayers then return end

		local friendIndex = BNGetFriendIndex(presenceID)

		if not friendIndex then return end

		local numGameAccounts = C_BattleNet.GetFriendNumGameAccounts(friendIndex)

		if numGameAccounts == 0 then return end

		local gameAccountInfo

		for accountIndex = 1, numGameAccounts do
			local info = C_BattleNet.GetFriendGameAccountInfo(friendIndex, accountIndex) or {}
			if BNGetInviteRestriction(info) == INVITE_RESTRICTION_NONE then
				gameAccountInfo = info
				break
			end
		end

		if not gameAccountInfo then return end

		if PlayerIsInParty(gameAccountInfo.playerGuid) then
			C_BattleNet.SendWhisper(presenceID,L["You are already in my group!"])
			return
		end

		local attemptInvite = true

		if db.guildOnly then
			attemptInvite = (IsInGuild() and IsGuildMember(gameAccountInfo.playerGuid)) or db.friendsAllowed
		end

		if not attemptInvite then return end

		local playerName

		if gameAccountInfo.realmName == GetRealmName() then
			playerName = gameAccountInfo.characterName
		else
			playerName = gameAccountInfo.characterName.."-"..gameAccountInfo.realmName:gsub(" ","")
		end

--[[
		if db.checkLevel then
			local playerLevel = gameAccountInfo.characterLevel

			if playerLevel < db.minLevel or playerLevel > db.maxLevel then
				if db.minLevel == db.maxLevel then
					C_BattleNet.SendWhisper(presenceID,string.format(L["Only those at level %s will be invited to this group."],db.minLevel))
				else
					C_BattleNet.SendWhisper(presenceID,string.format(L["Only those between level %s and %s will be invited to this group."],db.minLevel,db.maxLevel))
				end
				return
			end

			if (IsInRaid() or (db.autoConvertToRaid and db.limitGroupSize and not db.autoConvertOnlyOverFive and db.groupSize > db.autoConvertThreshold or (db.autoConvertToRaid and db.limitGroupSize and db.autoConvertOnlyOverFive and db.groupSize > 5))) and playerLevel < MIN_RAID_LEVEL then
				C_BattleNet.SendWhisper(presenceID,string.format(L["You need to be at least level %s to be invited to a raid group."],MIN_RAID_LEVEL))
				return
			end
		end
]]--
		Queue.AddToQueue(playerName,gameAccountInfo.gameAccountID,presenceID)

		if invitesRemaining <= 0 then
			local numInQueue = Queue.BNspotInQueue(presenceID)
			if self.OnUpdate.pause then
				self.OnUpdate.lastAdded = numInQueue
			end
			C_BattleNet.SendWhisper(presenceID,string.format(L["The group is full but you have been added to the queue as #%s."], numInQueue).." "..string.format(L["Whisper '%s' to be removed."],db.removeKeyword))
		end
	elseif (string.find(string.lower(msg), "^"..db.removeKeyword.."$")) then
		local playerIsInQueue, invited = Queue.BNisInQueue(presenceID)
		if playerIsInQueue then
			if not invited then
				Queue.BNremoveFromQueue(presenceID)
				C_BattleNet.SendWhisper(presenceID,L["You have been removed from the queue."])
			else
				C_BattleNet.SendWhisper(presenceID,L["Decline the group invitation."])
			end
		end
	end
end

function addon:GROUP_ROSTER_UPDATE()
	if not self.db.profile.enabled then return end
	local db = self.db.profile

	if self.OnUpdate.pause and CanConvertToRaid() then
		self.OnUpdate.pause = false
	end

	if not self.OnUpdate.pause and GetNumGroupMembers() == 0 then
		-- Clear the queue and send out whispers about a disband?
		-- Keep the queue and invite those in it?
		-- Add option for keeping or clearing the queue.
		Queue.ClearQueue()
	end
end

function addon:CHAT_MSG_SYSTEM(_, msg)
	if issecretvalue(msg) then return end

	if not self.db.profile.enabled then return end
	local db = self.db.profile
	local pattern = "(.+)"
	local match, player

	match, _, player = string.find(msg,JOINED_PARTY:gsub("%%s", pattern))
	if match then
		Queue.RemoveFromQueue(player)
	end

	match, _, player = string.find(msg,ERR_RAID_MEMBER_ADDED_S:gsub("%%s", pattern))
	if match then
		Queue.RemoveFromQueue(player)
	end

	match, _, player = string.find(msg,ERR_ALREADY_IN_GROUP_S:gsub("%%s", pattern))
	if match then
		Queue.RemoveFromQueue(player)
	end

	match, _, player = string.find(msg,ERR_DECLINE_GROUP_S:gsub("%%s", pattern))
	if match then
		Queue.RemoveFromQueue(player)
	end

	match, _, player = string.find(msg,ERR_BAD_PLAYER_NAME_S:gsub("%%s", pattern))
	if match then
		Queue.RetryInvite(player)
	end

	match, _, player = string.find(msg,ERR_INVITE_PLAYER_S:gsub("%%s", pattern))
	if match then
		Queue.SetTimeOut(player)
	end

	-- if string.find(msg,ERR_LEFT_GROUP_YOU) or string.find(msg,ERR_GROUP_DISBANDED) then 
		-- Queue.ClearQueue()
	-- end
	
	
	-- local messages ={
		-- JOINED_PARTY,
		-- ERR_ALREADY_IN_GROUP_S,
		-- -- ERR_BAD_PLAYER_NAME_S,
		-- ERR_DECLINE_GROUP_S
	-- }
	
	-- for _,v in ipairs(messages) do
		-- local match, _, player = string.find(msg,v:gsub("%%s", "(.+)"))
		-- if match then
			-- Queue.RemoveFromQueue(player)
			-- -- print(player)
			-- break

		-- end
	-- end
		
	-- if string.find(msg,ERR_BAD_PLAYER_NAME_S:gsub("%%s", "(.+)")) then
		-- local _,_,player = string.find(msg,ERR_BAD_PLAYER_NAME_S:gsub("%%s", "(.+)"))
		-- Queue.RetryInvite(player)
	-- end
	
	-- if string.find(msg,ERR_INVITE_PLAYER_S:gsub("%%s", "(.+)")) then
		-- local _,_,player = string.find(msg,ERR_INVITE_PLAYER_S:gsub("%%s", "(.+)"))
		-- Queue.SetTimeOut(player)
	-- end
	

	
	-- if string.find(msg,LEFT_PARTY:gsub("%%s", "(.+)")) then

	-- end
	-- if string.find(msg,JOINED_PARTY:gsub("%%s", "(.+)")) then
		-- -- local player = msg:gsub(JOINED_PARTY:gsub("%%s", ""),"")
		-- local _,_,player = string.find(msg,JOINED_PARTY:gsub("%%s", "(.+)"))
		-- Queue.RemoveFromQueue(player)
		-- -- if  UnitIsGroupLeader("player") and not IsInRaid() and db.autoConvertToRaid and (GetNumGroupMembers() >= db.autoConvertThreshold and db.groupSize > db.autoConvertThreshold) then
			-- -- C_PartyInfo.ConvertToRaid()
		-- -- end
	-- end
	-- if string.find(msg,ERR_ALREADY_IN_GROUP_S:gsub("%%s", "(.+)")) then 
		-- _,_,player = string.find(msg,ERR_ALREADY_IN_GROUP_S:gsub("%%s", "(.+)"))
		-- Queue.RemoveFromQueue(player)
	-- end
	-- if string.find(msg,ERR_BAD_PLAYER_NAME_S:gsub("%%s", "(.+)")) then
		-- _,_,player = string.find(msg,ERR_BAD_PLAYER_NAME_S:gsub("%%s", "(.+)"))
		-- Queue.RemoveFromQueue(player)
	-- end
	-- if string.find(msg,ERR_DECLINE_GROUP_S:gsub("%%s", "(.+)")) then 
		-- _,_,player = string.find(msg,ERR_DECLINE_GROUP_S:gsub("%%s", "(.+)"))
		-- Queue.RemoveFromQueue(player)
	-- end
	

end
--[[
	local  arg1, arg2, arg3, arg4, arg5, arg6, arg7, arg8, arg9, arg10, arg11, arg12, arg13, arg14, arg15, arg16 = ...
	print(1, arg1)
	print(2, arg2)
	print(3, arg3)
	print(4, arg4) 
	print(5, arg5)
	print(6, arg6) 
	print(7, arg7)
	print(8, arg8) 
	print(9, arg9)
	print(10, arg10) 
	print(11, arg11) 
	print(12, arg12)
	print(13, arg13)
	print(14, arg14)
	print(15, arg15)
	print(16, arg16)
]]--
function addon:PARTY_INVITE_REQUEST(event, player, isTank, isHealer, isDamage, isNativeRealm, isCrossShard, allowMultipleRoles, guid, questSessionActive)
	-- if not self.db.profile.enabled then return end
	if issecretvalue(guid) then return end
	if not self.db.profile.autoJoin then return end
	if IsGuildMember(guid) or PlayerIsFriend(guid) then
		AcceptGroup()
		local popup = StaticPopup_FindVisible("PARTY_INVITE")
		if popup then
			popup.inviteAccepted = 1
			StaticPopup_Hide("PARTY_INVITE")
		end
	end
end
