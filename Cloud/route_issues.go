package main

import "time"

// One row per computer and reason. Only expose these snapshots in the owner view.
type routeIssue struct {
	key, viewer string
	occurred    time.Time
	row         relayRow
}

func (m *liveRoutes) issue(user, device, reason string, relay bool) {
	if user == "" || device == "" {
		return
	}
	m.Lock()
	defer m.Unlock()
	now := time.Now()
	k := user + "/" + device
	c := m.clients[k]
	list := &m.failed
	if relay {
		list = &m.blocked
	}
	key := k + "/" + reason
	row := relayRow{user: user, Account: user, Stage: reason, LastSeen: now.Unix(), Phone: c.phone, Computer: c.computer}
	for i, item := range *list {
		if item.key == key {
			if row.LastSeen-item.row.LastSeen < 3600 {
				row.Number = item.row.Number
				if row.Phone == "" {
					row.Phone = item.row.Phone
				}
				if row.Computer == "" {
					row.Computer = item.row.Computer
				}
			}
			*list = append((*list)[:i], (*list)[i+1:]...)
			break
		}
	}
	if row.Number == 0 {
		m.serial++
		row.Number = m.serial
	}
	if len(*list) >= 500 {
		*list = (*list)[1:]
	}
	*list = append(*list, routeIssue{key: key, viewer: k, occurred: now, row: row})
}

// Record the first direct picture following each incident. Lease renewals
// and ICE state changes do not establish that the viewer received video.
func (m *liveRoutes) directPicture(user, device string, at time.Time) {
	if user == "" || device == "" {
		return
	}
	m.Lock()
	defer m.Unlock()
	viewer := user + "/" + device
	for _, list := range [][]routeIssue{m.blocked, m.failed} {
		for i := len(list) - 1; i >= 0; i-- {
			item := &list[i]
			if item.viewer == viewer && item.row.RecoveredAt == 0 && !at.Before(item.occurred) && at.Sub(item.occurred) < time.Hour {
				item.row.RecoveredAt = at.Unix()
			}
		}
	}
}
func issueRows(items *[]routeIssue, now time.Time) ([]relayRow, int) {
	rows := []relayRow{}
	users := map[string]bool{}
	for len(*items) > 0 && now.Unix()-(*items)[0].row.LastSeen >= 3600 {
		(*items)[0] = routeIssue{}
		*items = (*items)[1:]
	}
	for i := len(*items) - 1; i >= 0; i-- {
		r := (*items)[i].row
		users[r.user] = true
		rows = append(rows, r)
	}
	return rows, len(users)
}
func (m *liveRoutes) relayIssue(user, device, reason string) {
	if reason == "" {
		reason = "relay_check"
	}
	m.issue(user, device, reason, true)
}
