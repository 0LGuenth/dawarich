import { formatTime, translate } from "i18n"
import { Toast } from "maps_maplibre/components/toast"

/** The family members list, their markers and their shared history lines. */
export class FamilyManager {
  constructor(controller) {
    this.controller = controller
    this.memberCount = 0
    this._historyTimer = null
  }

  disconnect() {
    clearTimeout(this._historyTimer)
  }

  debouncedLoadHistory() {
    clearTimeout(this._historyTimer)
    this._historyTimer = setTimeout(() => this.loadHistory(), 300)
  }

  async loadMembers() {
    try {
      this.controller.loadingBadge.start("family")

      const response = await fetch("/api/v1/families/locations", {
        headers: {
          Accept: "application/json",
          "Content-Type": "application/json",
          Authorization: `Bearer ${this.controller.apiKeyValue}`,
        },
      })

      if (!response.ok) {
        if (response.status === 403) {
          Toast.info(translate("messages.family_feature_not_available"))
          this.controller.loadingBadge.finish("family", 0)
          return
        }
        throw new Error(`HTTP error! status: ${response.status}`)
      }

      const data = await response.json()
      const locations = data.locations || []
      const groups = data.groups || []

      this._allLocations = locations
      this.renderGroups(groups)
      this.applyVisibility()

      this.loadHistory()
    } catch (error) {
      console.error("[Maps V2] Failed to load family members:", error)
      Toast.error(translate("messages.failed_to_load_family_members"))
    }
  }

  async loadHistory() {
    try {
      const startAt = this.controller.startDateValue
      const endAt = this.controller.endDateValue
      if (!startAt || !endAt) return

      const params = new URLSearchParams({ start_at: startAt, end_at: endAt })
      const response = await fetch(
        `/api/v1/families/locations/history?${params}`,
        {
          headers: {
            Accept: "application/json",
            "Content-Type": "application/json",
            Authorization: `Bearer ${this.controller.apiKeyValue}`,
          },
        },
      )

      if (!response.ok) return

      const data = await response.json()
      const members = data.members || []

      for (const member of members) {
        member.color = this.memberColor(member.user_id)
      }

      this._historyData = members
      this.applyVisibility()
      this.updateInfoLines(members)
    } catch (error) {
      console.error("[Maps V2] Failed to load family history:", error)
    }
  }

  updateInfoLines(historyMembers) {
    if (!this.controller.hasFamilyMembersContainerTarget) return

    for (const member of historyMembers) {
      const infoEl = this.controller.familyMembersContainerTarget.querySelector(
        `[data-member-info="${member.user_id}"]`,
      )
      if (!infoEl || !member.sharing_since) continue

      const sharingDate = new Date(member.sharing_since)
      const daysSharing = Math.min(
        365,
        Math.floor(
          (Date.now() - sharingDate.getTime()) / (1000 * 60 * 60 * 24),
        ),
      )
      const formattedDate = sharingDate.toLocaleDateString(
        document.documentElement.lang || undefined,
        {
          month: "short",
          day: "numeric",
        },
      )

      infoEl.textContent = translate("family.sharing_since", {
        date: formattedDate,
        count: daysSharing,
      })
    }
  }

  renderGroups(groups) {
    if (!this.controller.hasFamilyMembersContainerTarget) return

    const container = this.controller.familyMembersContainerTarget

    if (!groups || groups.length === 0) {
      container.innerHTML = `<p class="text-xs text-base-content/60">${translate("family.none_sharing")}</p>`
      return
    }

    if (!this._disabledFamilies) {
      this._disabledFamilies = this._loadDisabledFamilies()
    }
    this._enabledFamilies = new Set()
    for (const group of groups) {
      if (!this._disabledFamilies.has(Number(group.family_id))) {
        this._enabledFamilies.add(group.family_id)
      }
    }
    this._lastGroups = groups

    container.replaceChildren(
      ...groups.map((group) => {
        const section = document.createElement("div")
        section.className = "mb-3"

        const header = document.createElement("label")
        header.className =
          "flex items-center gap-2 text-xs font-semibold uppercase tracking-wider text-base-content/50 mb-1 cursor-pointer"

        const checkbox = document.createElement("input")
        checkbox.type = "checkbox"
        checkbox.className = "toggle toggle-primary toggle-xs"
        checkbox.checked = this._enabledFamilies.has(group.family_id)
        checkbox.dataset.action =
          "change->maps--maplibre#toggleFamilyVisibility"
        checkbox.dataset.familyId = group.family_id

        const label = document.createElement("span")
        label.textContent = group.family_name

        header.append(checkbox, label)
        section.appendChild(header)

        for (const location of group.members) {
          section.appendChild(this.buildMemberRow(location))
        }
        return section
      }),
    )
  }

  toggleVisibility(event) {
    const familyId = Number(event.target.dataset.familyId)
    if (!this._disabledFamilies) {
      this._disabledFamilies = this._loadDisabledFamilies()
    }
    if (event.target.checked) {
      this._enabledFamilies.add(familyId)
      this._disabledFamilies.delete(familyId)
    } else {
      this._enabledFamilies.delete(familyId)
      this._disabledFamilies.add(familyId)
    }
    this._saveDisabledFamilies()
    this.applyVisibility()
  }

  get _disabledFamiliesStorageKey() {
    return "maps_v2_disabled_families"
  }

  _loadDisabledFamilies() {
    try {
      const raw = window.localStorage?.getItem(this._disabledFamiliesStorageKey)
      if (!raw) return new Set()
      const ids = JSON.parse(raw)
      if (!Array.isArray(ids)) return new Set()
      return new Set(ids.map(Number).filter((id) => !Number.isNaN(id)))
    } catch {
      return new Set()
    }
  }

  _saveDisabledFamilies() {
    try {
      window.localStorage?.setItem(
        this._disabledFamiliesStorageKey,
        JSON.stringify([...this._disabledFamilies]),
      )
    } catch {
      // localStorage unavailable; keep visibility in memory for this session.
    }
  }

  _visibleUserIds() {
    const visibleUserIds = new Set()
    if (!this._lastGroups || !this._enabledFamilies) return visibleUserIds
    for (const group of this._lastGroups) {
      if (!this._enabledFamilies.has(group.family_id)) continue
      for (const member of group.members) visibleUserIds.add(member.user_id)
    }
    return visibleUserIds
  }

  isMemberVisible(userId) {
    if (!this._lastGroups || !this._enabledFamilies) return true
    return this._visibleUserIds().has(userId)
  }

  applyVisibility() {
    const familyLayer = this.controller.layerManager.getLayer("family")
    if (!familyLayer || !this._lastGroups) return

    const visibleUserIds = this._visibleUserIds()
    const visible = (this._allLocations || []).filter((loc) =>
      visibleUserIds.has(loc.user_id),
    )

    familyLayer.loadMembers(visible)
    this.memberCount = visible.length
    this.controller.loadingBadge.finish("family", visible.length)

    const visibleHistory = (this._historyData || []).filter((member) =>
      visibleUserIds.has(member.user_id),
    )
    if (visibleHistory.length > 0) {
      familyLayer.loadMemberHistory(visibleHistory)
    } else {
      familyLayer.clearHistory()
    }
  }

  buildMemberRow(location) {
    const emailInitial =
      location.email_initial ||
      (location.name || location.email)?.charAt(0)?.toUpperCase() ||
      "?"
    const color = this.memberColor(location.user_id)
    const timeZone = this.controller.timezoneValue || "UTC"
    const lastSeenDay = new Date(location.updated_at).toLocaleDateString(
      document.documentElement.lang || undefined,
      { timeZone, month: "short", day: "numeric" },
    )
    const lastSeen = `${lastSeenDay} ${formatTime(location.updated_at, { timeZone })}`

    const row = document.createElement("div")
    row.className =
      "flex items-center gap-2 p-2 hover:bg-base-200 rounded-lg cursor-pointer transition-colors"
    row.dataset.action = "click->maps--maplibre#centerOnFamilyMember"
    row.dataset.memberId = location.user_id

    const avatar = document.createElement("div")
    Object.assign(avatar.style, {
      backgroundColor: color,
      color: "white",
      borderRadius: "50%",
      width: "24px",
      height: "24px",
      display: "flex",
      alignItems: "center",
      justifyContent: "center",
      fontSize: "12px",
      fontWeight: "bold",
      flexShrink: "0",
    })
    avatar.textContent = emailInitial

    const info = document.createElement("div")
    info.className = "flex-1 min-w-0"

    const emailDiv = document.createElement("div")
    emailDiv.className = "text-sm font-medium truncate"
    emailDiv.textContent =
      location.name || location.email || translate("common.unknown")

    const timeDiv = document.createElement("div")
    timeDiv.className = "text-xs text-base-content/60"
    timeDiv.textContent = lastSeen

    const statusDiv = document.createElement("div")
    statusDiv.className = "text-xs text-info/70"
    statusDiv.dataset.memberInfo = location.user_id

    info.append(emailDiv)
    if (location.address) {
      const addressDiv = document.createElement("div")
      addressDiv.className = "text-xs text-base-content/70 truncate"
      addressDiv.title = location.address
      addressDiv.textContent = location.address
      info.append(addressDiv)
    }
    info.append(timeDiv, statusDiv)
    row.append(avatar, info)
    return row
  }

  memberColor(userId) {
    const colors = [
      "#3b82f6",
      "#10b981",
      "#f59e0b",
      "#ef4444",
      "#8b5cf6",
      "#ec4899",
    ]
    const hash = userId
      .toString()
      .split("")
      .reduce((acc, char) => acc + char.charCodeAt(0), 0)
    return colors[hash % colors.length]
  }

  centerOnMember(event) {
    const memberId = event.currentTarget.dataset.memberId
    if (!memberId) return

    const familyLayer = this.controller.layerManager.getLayer("family")
    if (familyLayer) {
      familyLayer.centerOnMember(parseInt(memberId, 10))
    }
  }
}
