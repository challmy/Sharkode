package main

import (
	"errors"
	bolt "go.etcd.io/bbolt"
	"sync"
	"testing"
	"time"
)

func TestCommerceQuotaAndRefund(t *testing.T) {
	dir := t.TempDir()
	b, e := openBusiness(dir)
	if e != nil {
		t.Fatal(e)
	}
	configure := func(p policy) {
		t.Helper()
		if e := b.db.Update(func(tx *bolt.Tx) error { return save(tx, "settings", "policy", p) }); e != nil {
			t.Fatal(e)
		}
	}
	configure(policy{Enforced: true, Free: limits{1, -1, 1}, Member: unlimitedPro()})
	u, dev := "fixture", "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
	if e = b.db.Update(func(tx *bolt.Tx) error { return bindDevice(tx, u, dev, "bound") }); e != nil {
		t.Fatal(e)
	}
	if e = b.db.Update(func(tx *bolt.Tx) error { return bindDevice(tx, u, "other", "t") }); !errors.Is(e, errLimit) {
		t.Fatal("second device", e)
	}
	if e = b.deviceAccess(u, dev, "wrong", true, "1"); !errors.Is(e, errDenied) {
		t.Fatal("old credential", e)
	}
	var wg sync.WaitGroup
	ids := make(chan string, 8)
	for _, id := range []string{"first", "second", "third", "fourth"} {
		wg.Add(1)
		go func(id string) {
			defer wg.Done()
			if b.measure(u, dev, id, "reserve") == nil {
				ids <- id
			}
		}(id)
	}
	wg.Wait()
	close(ids)
	var winners []string
	for id := range ids {
		winners = append(winners, id)
	}
	if len(winners) != 1 {
		t.Fatal(winners)
	}
	if e = b.measure(u, dev, winners[0], "release"); e != nil {
		t.Fatal(e)
	}
	for _, phase := range []string{"reserve", "reserve", "commit", "commit"} {
		if e = b.measure(u, dev, "retry", phase); e != nil {
			t.Fatal(e)
		}
	}
	v, e := b.view(u)
	if e != nil || v.Confirmed != 1 {
		t.Fatal(v, e)
	}
	// Closed sales of consumables must never create fresh credits.
	retired := appleTx{TransactionID: "1234", OriginalTransactionID: "1234", ProductID: "org.example.communityapp.sends100", Quantity: 1, AppAccountToken: v.AppAccountToken}
	if err := b.apply(u, retired, true); !errors.Is(err, errDenied) {
		t.Fatal("retired product credited")
	}
	b.db.Close()
	b, e = openBusiness(dir)
	if e != nil {
		t.Fatal(e)
	}
	defer b.db.Close()
	sub := appleTx{TransactionID: "4321", OriginalTransactionID: "4321", ProductID: memberSKU, SignedDate: 4, ExpiresDate: time.Now().Add(24 * time.Hour).UnixMilli(), OfferType: 3}
	if e = b.apply(u, sub, false); !errors.Is(e, errDenied) {
		t.Fatal("offer requires signed ownership proof")
	}
	if e = b.apply(u, sub, true); e != nil {
		t.Fatal(e)
	}
	v, _ = b.view(u)
	if v.Until <= time.Now().Unix() || v.Limits.Daily != -1 {
		t.Fatal(v)
	}
	if e = b.measure(u, dev, "member", "reserve"); e != nil {
		t.Fatal(e)
	}
	var ignored appleTx
	if appleSigned("eyJhbGciOiJub25lIn0.e30.", &ignored) == nil {
		t.Fatal("accepted unsigned transaction")
	}
}

func TestQuotaOffCountsWithoutCharging(t *testing.T) {
	b, err := openBusiness(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer b.db.Close()
	const u = "quota-check"
	if err = b.db.Update(func(tx *bolt.Tx) error {
		p := policy{Free: limits{Daily: 0, Period: 0, Devices: 0}}
		if e := save(tx, "settings", "policy", p); e != nil {
			return e
		}
		if e := save(tx, "accounts", u, customer{Credits: 1}); e != nil {
			return e
		}
		return bindDevice(tx, u, "first", "device-key")
	}); err != nil {
		t.Fatal(err)
	}
	for _, op := range []string{"reserve", "commit"} {
		if err = b.measure(u, "first", "a", op); err != nil {
			t.Fatal(err)
		}
	}
	v, err := b.view(u)
	if err != nil || v.Credits != 1 || v.Confirmed != 1 {
		t.Fatal(v, err)
	}
	if err = b.db.Update(func(tx *bolt.Tx) error {
		c, e := person(tx, u)
		if e != nil {
			return e
		}
		c.Disabled = true
		return save(tx, "accounts", u, c)
	}); err != nil {
		t.Fatal(err)
	}
	if err = b.measure(u, "first", "b", "reserve"); !errors.Is(err, errDenied) {
		t.Fatal("disabled account", err)
	}
}

func TestFeaturePolicyIndependentOfQuota(t *testing.T) {
	b, err := openBusiness(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer b.db.Close()
	for _, quota := range []bool{false, true} {
		for _, reminders := range []bool{false, true} {
			for _, files := range []bool{false, true} {
				p := policy{Enforced: quota, TaskRemindersProOnly: reminders, FileUploadProOnly: files}
				if err := b.db.Update(func(tx *bolt.Tx) error { return save(tx, "settings", "policy", p) }); err != nil {
					t.Fatal(err)
				}
				for feature, restricted := range map[proFeature]bool{taskReminders: reminders, fileUpload: files} {
					allow, err := b.proFeatureAllowed("free", feature)
					if err != nil || allow == restricted {
						t.Fatalf("policy %+v feature %d allowed %v err %v", p, feature, allow, err)
					}
				}
			}
		}
	}
}

// Core and Canvas intentionally share one account-level allowance across computers.
func TestCoreCanvasSharedSendAllowance(t *testing.T) {
	b, err := openBusiness(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer b.db.Close()
	if err = b.db.Update(func(tx *bolt.Tx) error {
		return save(tx, "settings", "policy", policy{Enforced: true, Free: limits{1, -1, 3}, Member: unlimitedPro()})
	}); err != nil {
		t.Fatal(err)
	}
	for _, first := range []string{"Core", "Canvas"} {
		user := "shared-" + first
		for _, op := range []string{"reserve", "release"} {
			if err = b.measure(user, "desktop", "failed", op); err != nil {
				t.Fatal(err)
			}
		}
		for _, op := range []string{"reserve", "reserve", "commit", "commit"} {
			if err = b.measure(user, "desktop", first, op); err != nil {
				t.Fatal(err)
			}
		}
		if err = b.measure(user, "other-desktop", "next", "reserve"); !errors.Is(err, errLimit) {
			t.Fatal(first, err)
		}
	}
}
