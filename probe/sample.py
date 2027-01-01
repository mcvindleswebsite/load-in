"""Makes a playlist file as another iPhone's Load In would: sample.py SONG OUT"""
import hashlib, json, struct, sys, time
song, out = sys.argv[1:]
mark = b"LoadIn1\n"
audio = open(song, "rb").read()
entries = [
    {"sync_id": 123, "song": {"title": "Late Night", "artist": "Vindle", "album": "Tapes", "extension": "mp3"}},
    {"store_id": 1440833081, "song": {"title": "Parking Lot", "artist": "Vindle"}},
]
contents = json.dumps({
    "playlist": {"id": 7, "name": "Tapes", "entries": entries},
    "made": int(time.time() * 1000), "part": 1, "parts": 1,
    "files": [{"name": "songs/123.mp3", "at": 8, "size": len(audio), "sha1": hashlib.sha1(audio).hexdigest()}],
}).encode()
open(out, "wb").write(mark + audio + contents + struct.pack("<Q", len(contents)) + mark)
