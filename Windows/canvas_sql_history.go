package main

import (
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

const canvasCherry = "canvas-cherry-history"

// Limit both candidate count and raw SQLite input. Keep conversations out of
// the catalog and rank metadata using the same timestamp parser as other tools.
const cursorHeaderSQL = `
 SELECT CAST(value AS TEXT) AS raw FROM ItemTable
 WHERE key='composer.composerHeaders' AND length(CAST(value AS BLOB)) BETWEEN 2 AND 4194304 LIMIT 1
`
const cursorCatalogSQL = `WITH header AS (` + cursorHeaderSQL + `), hints AS (
 SELECT 'composerData:'||json_extract(h.value,'$.composerId') AS ref,
 coalesce(json_extract(h.value,'$.lastUpdatedAt'),json_extract(h.value,'$.updatedAt'),json_extract(h.value,'$.createdAt'),0) AS stamp
 FROM json_each((SELECT CASE WHEN json_valid(raw) THEN raw END FROM header),'$.allComposers') h
 WHERE h.type='object' AND json_type(h.value,'$.composerId')='text'
 AND length(json_extract(h.value,'$.composerId')) BETWEEN 1 AND 256
 AND coalesce(json_extract(h.value,'$.isArchived'),0)<>1
 LIMIT 16384
), preferred AS (
 SELECT ref,max(CASE WHEN CAST(stamp AS REAL)>=1000000000000 THEN CAST(stamp AS REAL)/1000
 WHEN CAST(stamp AS REAL)>=1000000000 THEN CAST(stamp AS REAL)
 ELSE coalesce(CAST(strftime('%s',stamp) AS REAL),0) END) AS ts
 FROM hints GROUP BY ref ORDER BY ts DESC LIMIT 64
), recent AS (
 SELECT rowid AS rid,length(CAST(value AS BLOB)) AS bytes FROM cursorDiskKV
 WHERE key GLOB 'composerData:*' AND length(CAST(value AS BLOB)) BETWEEN 2 AND 16777216
 ORDER BY rowid DESC LIMIT 1024
), candidates AS (
 SELECT rid,bytes,max(priority) AS priority FROM (
  SELECT rid,bytes,0 AS priority FROM recent
  UNION ALL
  SELECT k.rowid,length(CAST(k.value AS BLOB)),max(1,p.ts) FROM preferred p
  CROSS JOIN cursorDiskKV k ON k.key=p.ref WHERE length(CAST(k.value AS BLOB)) BETWEEN 2 AND 16777216
 ) GROUP BY rid ORDER BY priority DESC,rid DESC LIMIT 1024
), ranked AS (
 SELECT rid,priority,sum(bytes) OVER (ORDER BY priority DESC,rid DESC) AS consumed FROM candidates
)
SELECT k.key,CASE WHEN json_valid(CAST(k.value AS TEXT)) THEN
 CASE WHEN coalesce(json_extract(CAST(k.value AS TEXT),'$.isArchived'),0)<>1 THEN
 json_object('composerId',json_extract(CAST(k.value AS TEXT),'$.composerId'),
 'name',json_extract(CAST(k.value AS TEXT),'$.name'),
 'updatedAt',json_extract(CAST(k.value AS TEXT),'$.updatedAt'),
 'updated_at',json_extract(CAST(k.value AS TEXT),'$.updated_at'),
 'lastUpdatedAt',json_extract(CAST(k.value AS TEXT),'$.lastUpdatedAt'),
 'createdAt',json_extract(CAST(k.value AS TEXT),'$.createdAt'),
 'created_at',json_extract(CAST(k.value AS TEXT),'$.created_at'))
 END END AS metadata FROM ranked CROSS JOIN cursorDiskKV k ON k.rowid=ranked.rid
WHERE consumed<=67108864 ORDER BY priority DESC,rid DESC`
const cursorLegacySQL = "SELECT key,CAST(value AS TEXT) FROM cursorDiskKV WHERE key GLOB 'composerData:*' AND length(CAST(value AS BLOB)) BETWEEN 2 AND 16777216 ORDER BY rowid DESC LIMIT 1024"
const cherryCatalogSQL = "SELECT CAST(s.id AS TEXT), substr(s.name,1,160), CAST(s.updated_at AS TEXT) FROM sessions s WHERE EXISTS (SELECT 1 FROM session_messages m WHERE m.session_id=s.id AND m.role IN ('user','assistant')) ORDER BY s.updated_at DESC LIMIT 32"

func dbText(id string) string { return "CAST(X'" + hex.EncodeToString([]byte(id)) + "' AS TEXT)" }

// Pre-JSON winsqlite3: resolve a bounded set of header IDs with key lookups
// before spending the rest of the existing read budget on recent row IDs.
func cursorLegacyRecords(path string) [][]string {
	const limit = 4 << 20
	var entries struct {
		All []json.RawMessage `json:"allComposers"`
	}
	header := localSQL(path, cursorHeaderSQL, 1, 1, limit)
	if len(header) != 1 || json.Unmarshal([]byte(header[0][0]), &entries) != nil {
		return localSQL(path, cursorLegacySQL, 2, 1024, 24<<20)
	}
	type candidate struct {
		id    string
		stamp int64
	}
	var hints []candidate
	for _, raw := range entries.All[:min(len(entries.All), 16384)] {
		var row object
		if json.Unmarshal(raw, &row) != nil || cursorArchived(row) {
			continue
		}
		if id := cs(row["composerId"]); validCursorKey(id) {
			hints = append(hints, candidate{id, acpTimestamp(row)})
		}
	}
	sort.SliceStable(hints, func(i, j int) bool { return hints[i].stamp > hints[j].stamp })
	var wanted []string
	seen := map[string]bool{}
	for _, h := range hints {
		if seen[h.id] {
			continue
		}
		seen[h.id] = true
		wanted = append(wanted, "("+dbText("composerData:"+h.id)+","+strconv.Itoa(len(wanted))+")")
		if len(wanted) == 64 {
			break
		}
	}
	if len(wanted) == 0 {
		return localSQL(path, cursorLegacySQL, 2, 1024, 24<<20)
	}
	sql := `WITH wanted(ref,pos) AS (VALUES ` + strings.Join(wanted, ",") + `),
 recent AS (
  SELECT rowid AS rid FROM cursorDiskKV WHERE key GLOB 'composerData:*'
   AND length(CAST(value AS BLOB)) BETWEEN 2 AND 16777216 ORDER BY rowid DESC LIMIT 1024
 ), candidates AS (
  SELECT rid,64 AS priority FROM recent
  UNION ALL
  SELECT k.rowid,w.pos FROM wanted w CROSS JOIN cursorDiskKV k ON k.key=w.ref
   WHERE length(CAST(k.value AS BLOB)) BETWEEN 2 AND 16777216
 )
 SELECT k.key,CAST(k.value AS TEXT) FROM
  (SELECT rid FROM candidates GROUP BY rid ORDER BY min(priority),rid DESC LIMIT 1024) ranked
  CROSS JOIN cursorDiskKV k ON k.rowid=ranked.rid`
	return localSQL(path, sql, 2, 1024, 24<<20)
}

func historyDB(root *os.Root, rel string) string {
	f := historyOpen(root, rel)
	if f == nil {
		return ""
	}
	defer f.Close()
	path := filepath.Join(root.Name(), rel)
	resolved, e := filepath.EvalSymlinks(path)
	if e != nil || !strings.EqualFold(resolved, path) {
		return ""
	}
	for _, suffix := range []string{"-wal", "-shm", "-journal"} {
		if st, err := os.Lstat(path + suffix); err == nil && !st.Mode().IsRegular() {
			return ""
		}
	}
	return path
}
func (c *canvasClient) databaseSessions(root *os.Root, cherry bool) []object {
	rel := filepath.Join("Cursor", "User", "globalStorage", "state.vscdb")
	provider, query, columns, prefix := "Cursor", cursorCatalogSQL, 2, "editor/"
	if cherry {
		rel = filepath.Join("CherryStudio", "Data", "agents.db")
		provider, query, columns, prefix = "Cherry Studio", cherryCatalogSQL, 3, "cherry/"
	}
	path := historyDB(root, rel)
	if path == "" {
		return nil
	}
	if c.editors == nil {
		c.editors = map[string]editorRecord{}
	}
	var rows []object
	records := localSQL(path, query, columns, 1024, 24<<20)
	if !cherry && records == nil {
		// Some profiles only have cursorDiskKV. Keep the bounded metadata
		// projection even if ItemTable is missing.
		plain := strings.Replace(query, cursorHeaderSQL, "SELECT NULL AS raw", 1)
		records = localSQL(path, plain, columns, 1024, 24<<20)
	}
	if !cherry && records == nil {
		// Older winsqlite3 versions can lack JSON or window functions.
		records = cursorLegacyRecords(path)
	}
	for _, record := range records {
		var native, title string
		var stamp int64
		if cherry {
			native, title = record[0], record[1]
			stamp = acpTimestamp(object{"updatedAt": record[2]})
		} else {
			var o object
			if json.Unmarshal([]byte(record[1]), &o) != nil || cursorArchived(o) || record[0] != "composerData:"+cs(o["composerId"]) {
				continue
			}
			native, title = cs(o["composerId"]), cs(o["name"])
			stamp = acpTimestamp(o)
		}
		if native == "" || len(native) > 256 || strings.ContainsAny(native, ":\x00") {
			continue
		}
		if title == "" {
			title = provider + " 对话"
		}
		id := prefix + canvasKey(provider+"\x00"+native)
		if _, exists := c.editors[id]; exists {
			continue
		}
		row := object{"id": id, "provider": provider, "title": short(canvasRedact(title), 80), "preview": "", "access": "只读", "phase": "idle", "updated": stamp, "owned": false, "canSearch": true}
		c.editors[id] = editorRecord{path: rel, provider: provider, native: native, summary: row}
		rows = append(rows, row)
	}
	return rows
}

func (r editorRecord) databaseMessages(root *os.Root) ([]canvasLocalLine, bool) {
	path := historyDB(root, r.path)
	if path == "" {
		return nil, false
	}
	var rows []canvasLocalLine
	if r.provider == "Cherry Studio" {
		query := "SELECT CAST(id AS TEXT),role,CAST(content AS TEXT) FROM session_messages WHERE session_id=" + dbText(r.native) + " AND role IN ('user','assistant') AND length(CAST(content AS BLOB))<=4194304 ORDER BY created_at DESC,rowid DESC LIMIT 1500"
		records := localSQL(path, query, 3, 1500, 16<<20)
		for i := len(records) - 1; i >= 0; i-- {
			v := records[i]
			var msg object
			if json.Unmarshal([]byte(v[2]), &msg) != nil {
				continue
			}
			var parts []string
			for _, raw := range ca(msg["blocks"]) {
				b := co(raw)
				if b["type"] == "main_text" && cs(b["content"]) != "" {
					parts = append(parts, cs(b["content"]))
				}
			}
			if len(parts) > 0 {
				rows = append(rows, canvasLocalLine{canvasKey(v[0]), v[1], canvasRedact(strings.Join(parts, "\n"))})
			}
		}
		return rows, false
	}
	record := localSQL(path, "SELECT CAST(value AS TEXT) FROM cursorDiskKV WHERE key="+dbText("composerData:"+r.native)+" AND length(CAST(value AS BLOB))<=16777216", 1, 1, 16<<20)
	var o object
	if len(record) != 1 || json.Unmarshal([]byte(record[0][0]), &o) != nil || cursorArchived(o) || cs(o["composerId"]) != r.native {
		return nil, false
	}
	return cursorMessages(path, r.native, o)
}

func cursorArchived(o object) bool {
	return o["isArchived"] == true || o["isArchived"] == float64(1)
}

func validCursorKey(id string) bool {
	return id != "" && len(id) <= 256 && !strings.ContainsAny(id, ":\x00")
}

func cursorMessages(path, native string, session object) ([]canvasLocalLine, bool) {
	inline := ca(session["conversation"])
	headers := ca(session["fullConversationHeadersOnly"])
	byID := map[string]object{}
	for _, raw := range inline {
		b := co(raw)
		id := cs(b["bubbleId"])
		if validCursorKey(id) && cs(b["text"]) != "" {
			byID[id] = b
		}
	}
	// Headers describe the selected branch. Use inline text only by exact ID.
	// Old databases store the entire conversation inline with no headers.
	items := headers
	if len(items) == 0 {
		items = inline
	}
	start := max(0, len(items)-1500)
	partial := start > 0
	type entry struct {
		id     string
		bubble object
	}
	var order []entry
	var missing []string
	seen := map[string]bool{}
	for i := start; i < len(items); i++ {
		b := co(items[i])
		id := cs(b["bubbleId"])
		if id == "" && len(headers) == 0 {
			order = append(order, entry{":inline:" + strconv.Itoa(i), b})
			continue
		}
		if !validCursorKey(id) || seen[id] {
			continue
		}
		seen[id] = true
		if row := byID[id]; row != nil {
			b = row
		}
		if cs(b["text"]) == "" {
			missing = append(missing, id)
		}
		order = append(order, entry{id, b})
	}
	// Keep the newest references when the payload budget runs out. Never
	// enumerate all stored bubbles: they can include discarded branches.
	budget := 16 << 20
	for len(missing) > 0 && budget > 0 {
		var values []string
		for len(missing) > 0 && len(values) < 64 {
			id := missing[len(missing)-1]
			missing = missing[:len(missing)-1]
			values = append(values, "("+strconv.Itoa(len(values))+","+dbText("bubbleId:"+native+":"+id)+")")
		}
		query := "WITH wanted(pos,ref) AS (VALUES " + strings.Join(values, ",") + ") SELECT k.key,CAST(k.value AS TEXT) FROM (SELECT ref FROM wanted ORDER BY pos LIMIT -1) ranked CROSS JOIN cursorDiskKV k ON k.key=ranked.ref WHERE length(CAST(k.value AS BLOB))<=4194304"
		for _, v := range localSQL(path, query, 2, len(values), budget) {
			budget -= len(v[0]) + len(v[1])
			if budget < 0 {
				break
			}
			id := strings.TrimPrefix(v[0], "bubbleId:"+native+":")
			var b object
			if seen[id] && json.Unmarshal([]byte(v[1]), &b) == nil {
				byID[id] = b
			}
		}
	}
	var rows []canvasLocalLine
	for _, item := range order {
		b := item.bubble
		if cs(b["text"]) == "" {
			b = byID[item.id]
		}
		if b == nil {
			partial = true
			continue
		}
		if owner := cs(b["composerId"]); owner != "" && owner != native {
			partial = true
			continue
		}
		if id := cs(b["bubbleId"]); id != "" && id != item.id {
			partial = true
			continue
		}
		role := "user"
		switch b["type"] {
		case float64(1):
		case float64(2):
			role = "assistant"
		default:
			continue
		}
		if text := cs(b["text"]); text != "" {
			rows = append(rows, canvasLocalLine{canvasKey(item.id), role, canvasRedact(text)})
		}
	}
	return rows, partial
}
