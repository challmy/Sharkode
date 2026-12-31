package main

import (
	"encoding/json"
	bolt "go.etcd.io/bbolt"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"time"
)

// The opaque paging position is the last record returned, so new audit entries
// do not shift records into or out of a subsequent page.
type consoleRecord struct {
	ListPrice   int64      `json:",omitempty"`
	Trade       string     `json:",omitempty"`
	FirstPaid   bool       `json:",omitempty"`
	SignedAt    *time.Time `json:",omitempty"`
	Reason      string     `json:",omitempty"`
	PaidCount   int        `json:",omitempty"`
	Until       int64      `json:",omitempty"`
	Source      string     `json:",omitempty"`
	Price       *int64     `json:",omitempty"`
	Currency    string     `json:",omitempty"`
	ID          string
	User        string
	Description string
	State       string
	At          *time.Time `json:",omitempty"`
}

func consoleRecordFor(kind string, key, raw []byte) (consoleRecord, error) {
	row := consoleRecord{ID: string(key)}
	switch kind {
	case "audit":
		var a auditLine
		if err := json.Unmarshal(raw, &a); err != nil {
			return row, err
		}
		row.User, row.Description, row.At = a.User, a.Action, &a.At
		if a.Actor != "" {
			row.Description += " · " + a.Actor
		}
	case "devices":
		var d deviceBinding
		if err := json.Unmarshal(raw, &d); err != nil {
			return row, err
		}
		row.User, row.Description, _ = strings.Cut(row.ID, "/")
		row.State = "bound"
		if d.Revoked {
			row.State = "revoked"
		}
	case "transactions":
		var s sale
		if err := json.Unmarshal(raw, &s); err != nil {
			return row, err
		}
		signed := time.UnixMilli(s.Signed)
		row.User, row.Description, row.SignedAt = s.Owner, s.SKU, &signed
		row.Reason = s.Reason
		if s.Purchased > 0 {
			purchased := time.UnixMilli(s.Purchased)
			row.At = &purchased
		}
		if s.Owner == "" {
			row.User = "待关联账号"
		}
		row.Source = "store"
		if s.Offer == 3 {
			row.Source = "gift"
		}
		row.Price, row.Currency, row.Until = s.Price, s.Currency, s.Until
		row.State = "valid"
		if s.Revoked {
			row.State = "revoked"
		}
	}
	return row, nil
}

// Facet counts cover all states matching the search, plan and source before pagination. Apple prices
// are thousandths of the transaction currency, not developer proceeds.
type amountDay struct {
	Date       string
	CNYCents   *int64
	PaidOrders int
	RateDate   string `json:",omitempty"`
	RateSource string `json:",omitempty"`
	Gross      map[string]int64
}

type transactionSummary struct {
	Trend                            []amountDay `json:",omitempty"`
	Undated                          int         `json:",omitempty"`
	CNYCents                         *int64      `json:",omitempty"`
	RateSource                       string      `json:",omitempty"`
	RateDate                         string      `json:",omitempty"`
	MissingCurrency                  bool        `json:",omitempty"`
	Plans                            map[string]int
	Positive, Zero, Unknown, Revoked int
	Amounts                          map[string]int64
}

func (s *transactionSummary) add(r consoleRecord) string {
	switch {
	case r.State == "revoked":
		s.Revoked++
		return "revoked"
	case r.Price == nil || *r.Price < 0:
		s.Unknown++
		return "unknown"
	case *r.Price == 0:
		s.Zero++
		return "zero"
	default:
		s.Positive++
		if storeProduct(r.Description) {
			s.Plans[r.Description]++
		}
		if r.Currency != "" {
			s.Amounts[r.Currency] += *r.Price
		} else {
			s.MissingCurrency = true
		}
		return "positive"
	}
}

func (g *gateway) records(w http.ResponseWriter, r *http.Request) {
	kind := r.PathValue("kind")
	allowed := map[string]map[string]bool{
		"audit": {"": true}, "devices": {"": true, "bound": true, "revoked": true},
		"transactions": {"": true, "valid": true, "revoked": true, "positive": true, "unknown": true, "zero": true},
	}
	states, ok := allowed[kind]
	if !ok {
		http.NotFound(w, r)
		return
	}
	params := r.URL.Query()
	q := strings.ToLower(strings.TrimSpace(params.Get("q")))
	state, after := params.Get("state"), params.Get("after")
	size, validSize := requestedSize(params)
	numbered := params.Has("page")
	page := 1
	if numbered {
		var e error
		page, e = strconv.Atoi(params.Get("page"))
		if e != nil || page < 1 || page > 10000000 || after != "" {
			http.Error(w, "无效页码", 400)
			return
		}
	}
	total := 0
	summary := transactionSummary{Plans: make(map[string]int), Amounts: make(map[string]int64)}
	if !validSize || !states[state] || len(q) > 160 || len(after) > 256 {
		http.Error(w, "无效查询条件", 400)
		return
	}
	owner := params.Get("owner")
	if params.Has("owner") && (kind != "transactions" || owner == "" || len(owner) > 160 || owner == "待关联账号") {
		http.Error(w, "无效账号", 400)
		return
	}
	paid := make(map[string]int)
	earliest := make(map[string]consoleRecord)
	incomplete := make(map[string]bool)
	source, plan, order := params.Get("source"), params.Get("plan"), params.Get("sort")
	if source == "" {
		source = "orders"
	}
	if kind == "transactions" && ((source != "all" && source != "orders" && source != "android" && source != "store" && source != "gift") ||
		(plan != "" && plan != "安卓时长会员" && !storeProduct(plan)) || (order != "" && order != "purchase" && order != "purchaseAsc" && order != "signed" && order != "priceAsc" && order != "priceDesc")) {
		http.Error(w, "无效交易筛选", 400)
		return
	}
	var from, to time.Time
	if kind == "transactions" && (params.Has("start") || params.Has("end")) {
		span, end, ok := reportWindow(w, r)
		if !ok {
			return
		}
		from = end.AddDate(0, 0, 1-span).Add(-8 * time.Hour)
		to = end.Add(16 * time.Hour)
	}
	calendar := numbered && owner == "" && params.Get("calendar") == "1"
	byDay := map[string]*transactionSummary{}
	addDay := func(row consoleRecord) {
		date := bizDate(*row.At).Format(time.DateOnly)
		if byDay[date] == nil {
			byDay[date] = &transactionSummary{Amounts: map[string]int64{}, Plans: map[string]int{}}
		}
		byDay[date].add(row)
	}
	rows := make([]consoleRecord, 0, size)
	next := ""
	err := g.biz.db.View(func(tx *bolt.Tx) error {
		addTransaction := func(row consoleRecord) {
			if owner != "" && row.User != owner {
				return
			}
			if row.State == "valid" && row.Price != nil && *row.Price > 0 && row.User != "待关联账号" {
				paid[row.User]++
				first := earliest[row.User]
				if row.At == nil {
					incomplete[row.User] = true
				} else if first.At == nil || row.At.Before(*first.At) {
					earliest[row.User] = row
				}
			}
			if q != "" && !strings.Contains(strings.ToLower(row.User+" "+row.Description+" "+row.ID+" "+row.Trade), q) {
				return
			}
			if (source == "all" || source == "orders" && row.Source != "gift" || row.Source == source) && (plan == "" || row.Description == plan) {
				outside := !from.IsZero() && (row.At == nil || row.At.Before(from) || !row.At.Before(to))
				// Keep unselected dates visible without including them in the selected totals.
				if outside && calendar && row.At != nil && row.State != "revoked" && row.Price != nil && *row.Price > 0 && (state == "" || state == row.State || state == "positive") {
					addDay(row)
				}
				if outside {
					return
				}
				category := summary.add(row)
				if state != "" && state != row.State && state != category {
					return
				}
				if numbered && owner == "" && category == "positive" {
					if row.At == nil {
						summary.Undated++
					} else {
						addDay(row)
					}
				}
				rows = append(rows, row)
			}
		}
		if kind == "transactions" && (source == "android" || source == "orders" || source == "all") {
			if err := androidRecords(tx, addTransaction); err != nil {
				return err
			}
		}
		cur := bucket(tx, kind).Cursor()
		k, v := cur.Last()
		if after != "" && kind != "transactions" {
			k, v = cur.Seek([]byte(after))
			if k == nil {
				k, v = cur.Last()
			} else {
				k, v = cur.Prev()
			}
		}
		for ; k != nil; k, v = cur.Prev() {
			row, err := consoleRecordFor(kind, k, v)
			if err != nil {
				return err
			}
			if kind == "transactions" {
				addTransaction(row)
				continue
			}
			if kind != "transactions" && state != "" && state != row.State {
				continue
			}
			if q != "" && !strings.Contains(strings.ToLower(row.User+" "+row.Description+" "+row.ID), q) {
				continue
			}
			if numbered {
				total++
				if total > (page-1)*size && len(rows) < size {
					rows = append(rows, row)
				}
				continue
			}
			if len(rows) == size {
				next = rows[len(rows)-1].ID
				break
			}
			rows = append(rows, row)
		}
		return nil
	})
	if err != nil {
		w.WriteHeader(500)
		return
	}
	if kind == "transactions" {
		sort.Slice(rows, func(i, j int) bool {
			a, b := rows[i], rows[j]
			if order == "priceAsc" || order == "priceDesc" {
				if (a.Price == nil) != (b.Price == nil) {
					return a.Price != nil
				}
				if a.Price != nil {
					if a.Currency != b.Currency {
						return a.Currency < b.Currency
					}
					if *a.Price != *b.Price {
						if order == "priceAsc" {
							return *a.Price < *b.Price
						}
						return *a.Price > *b.Price
					}
				}
			}
			if order == "signed" {
				a.At, b.At = a.SignedAt, b.SignedAt
			}
			if a.At == nil || b.At == nil {
				if a.At == b.At {
					return a.ID > b.ID
				}
				return a.At != nil
			}
			if !a.At.Equal(*b.At) {
				if order == "purchaseAsc" {
					return a.At.Before(*b.At)
				}
				return a.At.After(*b.At)
			}
			return a.ID > b.ID
		})
		total = len(rows)
		start := min((page-1)*size, total)
		if after != "" {
			for start < total && rows[start].ID != after {
				start++
			}
			start = min(start+1, total)
		}
		end := min(start+size, total)
		rows = rows[start:end]
		for i := range rows {
			rows[i].PaidCount = paid[rows[i].User]
			rows[i].FirstPaid = !incomplete[rows[i].User] && earliest[rows[i].User].ID == rows[i].ID
		}
		if end < total {
			next = rows[len(rows)-1].ID
		}
	}
	if numbered {
		result := map[string]any{"rows": rows, "total": total, "page": page, "pageSize": size}
		if kind == "transactions" {
			primary, backup, now := g.fx.Load(), g.fxBackup.Load(), time.Now()
			summary.convertAvailable(primary, backup, now)
			for date, daily := range byDay {
				if summary.RateSource == "ExchangeRate-API" {
					daily.convertAvailable(nil, backup, now)
				} else {
					daily.convertAvailable(primary, backup, now)
				}
				summary.Trend = append(summary.Trend, amountDay{Date: date, CNYCents: daily.CNYCents, PaidOrders: daily.Positive, RateDate: daily.RateDate, RateSource: daily.RateSource, Gross: daily.Amounts})
			}
			sort.Slice(summary.Trend, func(i, j int) bool { return summary.Trend[i].Date < summary.Trend[j].Date })
			result["summary"] = summary
		}
		respond(w, result)
		return
	}
	respond(w, map[string]any{"rows": rows, "next": next})
}

// Resolve the price of an older local record against Apple's signed transaction.
func (g *gateway) transactionAmount(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !decimalID.MatchString(id) {
		http.NotFound(w, r)
		return
	}
	var s sale
	if err := g.biz.db.View(func(tx *bolt.Tx) error { return load(tx, "transactions", id, &s) }); err != nil {
		w.WriteHeader(500)
		return
	}
	if s.SKU == "" {
		http.NotFound(w, r)
		return
	}
	if s.Price == nil {
		a, err := lookup(r.Context(), id, environment())
		if err != nil || a.ProductID != s.SKU {
			http.Error(w, "暂时无法从 App Store 核实金额", 502)
			return
		}
		s.Price, s.Currency = a.Price, a.Currency
	}
	respond(w, map[string]any{"price": s.Price, "currency": s.Currency})
}
