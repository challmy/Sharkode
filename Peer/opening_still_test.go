package peer

import "testing"

func TestOpeningPreviewNeverReplacesVideo(t *testing.T) {
	for _, preview := range []bool{false, true} {
		v := videoPath{packets: make(chan receivedVideo, videoQueueSize)}
		still := receivedVideo{data: []byte("\x00SP1jpeg")}
		if preview {
			if !v.enqueue(still, false) {
				t.Fatal("early")
			}
			<-v.packets
		}
		for i := 0; i < len(v.posted)*2; i++ {
			if !v.enqueue(receivedVideo{data: []byte("video")}, true) {
				t.Fatal("video")
			}
			<-v.packets
		}
		if v.enqueue(still, false) {
			t.Fatal("late")
		}
	}
}

func TestOpeningStillWire(t *testing.T) {
	host, phone, _ := openingPair(t)
	payload := make([]byte, 44000)
	copy(payload, "\x00SP1")
	if err := host.Send(payload); err != nil {
		t.Fatal(err)
	}
	if err := host.Send([]byte("rpc")); err != nil {
		t.Fatal(err)
	}
	b, err := phone.Read(2500)
	if err != nil || string(b) != "rpc" {
		t.Fatal("rpc crossed video", len(b), err)
	}
	got, err := phone.ReadVideoTimed(1000)
	if err != nil || len(got) != len(payload)+16 || string(got[16:]) != string(payload) {
		t.Fatal("video", len(got), err)
	}
}
