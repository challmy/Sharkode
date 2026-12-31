package main

import (
	"context"
	"encoding/json"
	"fmt"
	bolt "go.etcd.io/bbolt"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestConsoleRecordsPagingAndPrivacy(t *testing.T) {
	dir := t.TempDir()
	biz, err := openBusiness(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer biz.db.Close()
	g := gateway{dir: dir, biz: biz}
	err = biz.db.Update(func(tx *bolt.Tx) error {
		for i := 0; i < 28; i++ {
			if err := recordAdmin(tx, fmt.Sprintf("credit adjustment %02d", i), "fixture"); err != nil {
				return err
			}
		}
		if err := save(tx, "devices", "fixture/desktop", deviceBinding{Fingerprint: "private-fingerprint", Revoked: true}); err != nil {
			return err
		}
		return save(tx, "transactions", "123", sale{Owner: "fixture", SKU: "sample", Signed: 1234000, Revoked: true})
	})
	if err != nil {
		t.Fatal(err)
	}
	h := g.adminHandler()
	get := func(url string) *httptest.ResponseRecorder {
		w := httptest.NewRecorder()
		h.ServeHTTP(w, httptest.NewRequest("GET", url, nil))
		return w
	}
	day := routeDay()
	g.addRoute(day+"/ws", 750000000)
	g.addRoute(day+"/rpc", 250000000)
	g.addRoute("2001-01-01/ws", 333)
	g.flushRoute()
	var live struct {
		Today struct {
			Date       string
			WS, RPC    int
			PricePerGB float64
		}
	}
	result := get("/api/overview/live")
	if result.Code != 200 || result.Header().Get("Cache-Control") != "no-store" || json.Unmarshal(result.Body.Bytes(), &live) != nil || live.Today.Date != day || live.Today.WS != 750000000 || live.Today.RPC != 250000000 || live.Today.PricePerGB != 0.8 {
		t.Fatal(result.Body.String())
	}
	var out struct {
		Rows []consoleRecord
		Next string
	}
	read := func(url string) {
		t.Helper()
		w := get(url)
		if w.Code != 200 {
			t.Fatal(w.Code, url)
		}
		out.Rows = nil
		if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil {
			t.Fatal(err)
		}
	}
	read("/api/records/audit?q=FIXTURE")
	if len(out.Rows) != 25 || out.Next == "" {
		t.Fatal("first page", len(out.Rows))
	}
	next := out.Next
	if err = biz.db.Update(func(tx *bolt.Tx) error { return recordAdmin(tx, "newer", "fixture") }); err != nil {
		t.Fatal(err)
	}
	read("/api/records/audit?q=fixture&after=" + next)
	if len(out.Rows) != 3 || out.Rows[0].Description != "credit adjustment 02" || out.Next != "" {
		t.Fatal("unstable page")
	}
	read("/api/records/devices?state=revoked&q=desk")
	if len(out.Rows) != 1 || out.Rows[0].User != "fixture" || strings.Contains(get("/api/records/devices").Body.String(), "private-fingerprint") {
		t.Fatal("device data")
	}
	read("/api/records/transactions?state=revoked")
	if len(out.Rows) != 1 || out.Rows[0].SignedAt.Unix() != 1234 || out.Rows[0].At != nil {
		t.Fatal("transaction time")
	}
	if get("/api/records/devices?state=invalid").Code != 400 || get("/api/records/settings").Code != 404 {
		t.Fatal("record filter")
	}
	var overview struct{ Days []struct{ Count int } }
	if err = json.Unmarshal(get("/api/overview?days=30").Body.Bytes(), &overview); err != nil || len(overview.Days) != 30 || get("/api/overview?days=-1").Code != 400 {
		t.Fatal("period selection", err)
	}
}

func TestTransactionSortAndCategory(t *testing.T) {
	b, err := openBusiness(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer b.db.Close()
	low, high := int64(0), int64(9900)
	err = b.db.Update(func(tx *bolt.Tx) error {
		for id, s := range map[string]sale{
			"1": {SKU: memberSKU, Purchased: 4000, Signed: 2000, Price: &high, Currency: "CNY"},
			"2": {SKU: yearlySKU, Purchased: 3000, Signed: 3000},
			"3": {SKU: memberSKU, Purchased: 2000, Signed: 4000, Price: &low, Currency: "CNY"},
			"4": {SKU: quarterlySKU, Purchased: 5000, Signed: 1000, Offer: 3, Price: &low, Currency: "CNY"},
		} {
			if e := save(tx, "transactions", id, s); e != nil {
				return e
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	g := gateway{biz: b}
	for query, want := range map[string]string{"": "123", "?sort=signed": "321", "?sort=priceAsc": "312", "?sort=priceDesc": "132", "?source=gift&plan=" + quarterlySKU: "4", "?source=all&plan=" + memberSKU: "13", "?source=all&after=1": "23"} {
		r := httptest.NewRequest("GET", "/records"+query, nil)
		r.SetPathValue("kind", "transactions")
		w := httptest.NewRecorder()
		g.records(w, r)
		var out struct{ Rows []consoleRecord }
		if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil {
			t.Fatal(err)
		}
		ids := ""
		for _, row := range out.Rows {
			ids += row.ID
		}
		if ids != want {
			t.Errorf("%s got %s want %s", query, ids, want)
		}
	}
}

func TestTransactionFacets(t *testing.T) {
	b, err := openBusiness(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer b.db.Close()
	if err = b.db.Update(func(tx *bolt.Tx) error {
		for i := 0; i < 15; i++ {
			amount := int64(9800)
			row := sale{SKU: memberSKU, Price: &amount, Currency: "CNY", Signed: int64(1000 + i), Until: 12345}
			switch i {
			case 0:
				row.Revoked = true
			case 1:
				row.Price = nil
			case 2:
				amount = 0
			case 3:
				row.Currency = "USD"
				amount = 4990
			case 4:
				row.Offer = 3
			}
			if err := save(tx, "transactions", fmt.Sprint(i), row); err != nil {
				return err
			}
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	g := gateway{biz: b}
	for state, want := range map[string]int{"": 14, "positive": 11, "zero": 1, "revoked": 1, "valid": 13, "unknown": 1} {
		r := httptest.NewRequest("GET", "/records?page=1&pageSize=10&state="+state, nil)
		r.SetPathValue("kind", "transactions")
		w := httptest.NewRecorder()
		g.records(w, r)
		var out struct {
			Summary transactionSummary
			Total   int
			Rows    []consoleRecord
		}
		if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil {
			t.Fatal(err)
		}
		s := out.Summary
		if out.Total != want || len(out.Rows) != min(want, 10) || out.Rows[0].Until != 12345 || s.Positive != 11 || s.Plans[memberSKU] != 11 || s.Revoked != 1 || s.Unknown != 1 || s.Zero != 1 || s.Amounts["CNY"] != 98000 || s.Amounts["USD"] != 4990 {
			t.Errorf("%s: %d %+v", state, out.Total, s)
		}
	}
}

func TestPurchaseHistory(t *testing.T) {
	b, err := openBusiness(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer b.db.Close()
	const u = "one@example.org"
	profile, err := b.view(u)
	if err != nil {
		t.Fatal(err)
	}
	price := int64(9800)
	a := appleTx{TransactionID: "101", OriginalTransactionID: "101", ProductID: memberSKU, AppAccountToken: profile.AppAccountToken, Price: &price, Currency: "CNY", PurchaseDate: 1000, SignedDate: 1100, ExpiresDate: 800000, TransactionReason: "PURCHASE"}
	renewal, resigned := a, a
	renewal.TransactionID = "102"
	renewal.TransactionReason = "RENEWAL"
	renewal.PurchaseDate = 2000
	renewal.SignedDate = 2100
	resigned.SignedDate = 9000
	for _, v := range []appleTx{a, renewal, resigned} {
		if e := b.apply(u, v, true); e != nil {
			t.Fatal(e)
		}
	}
	zero := int64(0)
	if err := b.db.Update(func(tx *bolt.Tx) error {
		for id, s := range map[string]sale{
			"103": {Owner: u, SKU: memberSKU, Offer: 3, Price: &zero, Signed: 3500},
			"104": {Owner: "someone@example.org", SKU: memberSKU, Price: &price, Purchased: 4100},
			"105": {Owner: u, SKU: memberSKU, Price: &price, Purchased: 4000, Revoked: true},
		} {
			if err := save(tx, "transactions", id, s); err != nil {
				return err
			}
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	b.fillPurchaseDates(context.Background(), func(_ context.Context, id, env string) (appleTx, error) {
		if id != "103" {
			t.Fatal(id)
		}
		return appleTx{ProductID: memberSKU, TransactionID: id, PurchaseDate: 3000, SignedDate: 9900}, nil
	})
	g := gateway{biz: b}
	r := httptest.NewRequest("GET", "/records?source=all&sort=purchase&owner=one%40example.org&page=1", nil)
	r.SetPathValue("kind", "transactions")
	w := httptest.NewRecorder()
	g.records(w, r)
	var out struct {
		Rows    []consoleRecord
		Summary transactionSummary
		Total   int
	}
	if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil {
		t.Fatal(err)
	}
	rows := out.Rows
	if len(rows) != 4 || out.Total != 4 || out.Summary.Amounts["CNY"] != 19600 || rows[0].State != "revoked" || rows[1].Source != "gift" || rows[1].SignedAt.UnixMilli() != 3500 || rows[2].Reason != "RENEWAL" || rows[3].ID != "101" || !rows[3].FirstPaid || rows[3].PaidCount != 2 || rows[3].SignedAt.UnixMilli() != 9000 {
		t.Fatal(w.Body.String())
	}
}

func TestAndroidOrderHistory(t *testing.T) {
	dir := t.TempDir()
	b, err := openBusiness(dir)
	if err != nil {
		t.Fatal(err)
	}
	user := "buyer@example.org"
	c := customer{Token: "private-token", NowLifetime: true, NowChecked: 100}
	err = b.db.Update(func(tx *bolt.Tx) error {
		if e := tx.DeleteBucket([]byte(androidHistory)); e != nil {
			return e
		}
		if e := save(tx, "accounts", user, c); e != nil {
			return e
		}
		if e := save(tx, "tokens", c.Token, user); e != nil {
			return e
		}
		order := appOrder{ID: strings.Repeat("1", 32), SKU: lifetimeSKU, Trade: "trade-legacy", State: "paid", Token: c.Token, Amount: "18.50"}
		return save(tx, payTable, order.ID, order)
	})
	b.db.Close()
	if err != nil {
		t.Fatal(err)
	}
	b, err = openBusiness(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer b.db.Close()
	if err = b.db.Update(func(tx *bolt.Tx) error { return recordEntitlement(tx, user, c, true, 0, 120, true, nil) }); err != nil {
		t.Fatal(err)
	}
	g := gateway{biz: b}
	for query, count := range map[string]int{"": 2, "source=android": 2, "source=store": 0, "q=trade-legacy": 1, "state=unknown": 1, "owner=other": 0} {
		req := httptest.NewRequest("GET", "/records?page=1&"+query, nil)
		req.SetPathValue("kind", "transactions")
		w := httptest.NewRecorder()
		g.records(w, req)
		var out struct {
			Total   int
			Summary transactionSummary
		}
		if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &out) != nil || out.Total != count || strings.Contains(w.Body.String(), c.Token) {
			t.Fatal(query, w.Body.String())
		}
		if query == "" && (out.Summary.Amounts["CNY"] != 18500 || out.Summary.Unknown != 1) {
			t.Fatal(out.Summary)
		}
	}
}

func TestTransactionCalendarAndSalesTrend(t *testing.T) {
	dir := t.TempDir()
	b, err := openBusiness(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer b.db.Close()
	g := gateway{dir: dir, biz: b}
	now := time.Now()
	date := bizDate(now).AddDate(0, 0, -2)
	start := date.Add(-8 * time.Hour)
	g.fx.Store(&referenceRates{now.UTC().Format(time.DateOnly), map[string]float64{"CNY": 7, "USD": 1}})
	if err = b.db.Update(func(tx *bolt.Tx) error {
		for i, stamp := range []int64{start.UnixMilli() - 1, start.UnixMilli(), start.Add(time.Hour).UnixMilli(), start.Add(24*time.Hour).UnixMilli() - 1, start.Add(24 * time.Hour).UnixMilli(), 0, start.Add(2 * time.Hour).UnixMilli()} {
			price := int64(1000)
			row := sale{Owner: "member", SKU: memberSKU, Currency: "CNY", Purchased: stamp, Signed: now.UnixMilli(), Price: &price, Revoked: i == 6}
			if i == 2 {
				row.Currency = "USD"
			}
			if i == 4 {
				row.Currency = "ZZZ"
			}
			if err := save(tx, "transactions", fmt.Sprint(i), row); err != nil {
				return err
			}
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	handler := g.adminHandler()
	type result struct {
		Summary transactionSummary
		Rows    []consoleRecord
		Total   int
	}
	read := func(params string, code int) result {
		t.Helper()
		r := httptest.NewRequest("GET", "/api/records/transactions?page=1&pageSize=10"+params, nil)
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		var res result
		if w.Code != code || code == 200 && json.Unmarshal(w.Body.Bytes(), &res) != nil {
			t.Fatalf("%s: %d %s", params, w.Code, w.Body.String())
		}
		return res
	}
	day := date.Format(time.DateOnly)
	window := "&start=" + day + "&end=" + day
	res := read(window, 200)
	if res.Total != 4 || res.Rows[0].ID != "3" || res.Rows[3].ID != "1" || res.Rows[3].FirstPaid || res.Summary.Revoked != 1 || len(res.Summary.Trend) != 1 {
		t.Fatalf("day filtering %+v", res)
	}
	if cal := read(window+"&calendar=1", 200); cal.Total != res.Total || cal.Summary.Positive != res.Summary.Positive || len(cal.Summary.Trend) != 3 {
		t.Fatal("calendar must retain surrounding days without changing selected orders", cal)
	}
	point := res.Summary.Trend[0]
	if point.Date != day || point.PaidOrders != 3 || point.CNYCents == nil || *point.CNYCents != 900 {
		t.Fatalf("currency basket %+v", point)
	}
	if got := read(window+"&sort=purchaseAsc", 200); got.Rows[0].ID != "1" || got.Rows[3].ID != "3" {
		t.Fatal(got)
	}
	if got := read(window+"&state=revoked", 200); got.Total != 1 || len(got.Summary.Trend) != 0 {
		t.Fatal(got)
	}
	if got := read("&sort=purchaseAsc", 200); got.Total != 7 || got.Rows[6].At != nil || got.Summary.Undated != 1 || len(got.Summary.Trend) != 3 || got.Summary.Trend[2].CNYCents != nil {
		t.Fatal(got)
	}
	read("&start="+day, 400)
	read("&start=2001-01-01&end="+day, 400)
	report, err := g.growth(3, date.AddDate(0, 0, 2), now)
	if err != nil {
		t.Fatal(err)
	}
	a, bad, empty := report.Days[0], report.Days[1], report.Days[2]
	if a.DailyPayers != 1 || a.PaidOrders != 3 || a.CNYCents == nil || *a.CNYCents != 900 || bad.CNYCents != nil || empty.CNYCents == nil || *empty.CNYCents != 0 {
		t.Fatalf("growth %+v", report.Days)
	}
}
