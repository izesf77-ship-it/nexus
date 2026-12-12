// NEXUS two-client call harness: in-browser endpoint.
//
// Loaded by Playwright Chromium/Edge (headless). It is a thin wrapper around the
// official livekit-client SDK; window.__h is the RPC surface the Node driver
// uses. Media is real: getUserMedia -> WebRTC encode -> LiveKit SFU -> WebRTC
// decode -> analyser/canvas measurements. With `e2ee: true` the SDK's
// insertable-streams frame cryptor encrypts/decrypts every frame with the
// supplied key, exactly like a shipped call would.
import {
  Room,
  RoomEvent,
  Track,
  createLocalAudioTrack,
  createLocalVideoTrack,
  ExternalE2EEKeyProvider,
} from '/sdk/livekit-client.esm.mjs';

const state = {
  room: null,
  keyProvider: null,
  events: [],
  encStatus: new Map(), // participant identity -> E2EE active (from room events)
  remoteAudio: new Map(), // identity -> meter record
  remoteVideo: new Map(), // identity -> meter record
  audioCtx: null,
  joins: 0,
};

// Event payloads must stay JSON-serializable: some livekit-client callbacks pass
// Participant objects (with SDK internals) rather than plain identities. Logging
// the object would also print SDK internals to the browser console.
function participantIdentity(p) {
  if (!p) return null;
  if (typeof p === 'string') return p;
  return typeof p.identity === 'string' ? p.identity : null;
}

function pushEvent(obj) {
  state.events.push({ t: Date.now(), ...obj });
  // Also rendered in the page: Playwright captures console output into the
  // harness log, which is the human-readable trace for the media phases.
  const line = JSON.stringify(obj);
  // eslint-disable-next-line no-console
  console.log(line);
  const el = document.getElementById('log');
  if (el) {
    const div = document.createElement('div');
    div.className = 'row';
    div.textContent = line;
    el.appendChild(div);
  }
}

function ensureAudioCtx() {
  if (!state.audioCtx) {
    const Ctor = window.AudioContext || window.webkitAudioContext;
    state.audioCtx = new Ctor({ sampleRate: 48000 });
  }
  if (state.audioCtx.state === 'suspended') state.audioCtx.resume().catch(() => {});
  return state.audioCtx;
}

function startAudioMeter(track, identity) {
  const ctx = ensureAudioCtx();
  const audioEl = document.createElement('audio');
  audioEl.autoplay = true;
  audioEl.muted = true;
  document.body.appendChild(audioEl);
  track.attach(audioEl);
  audioEl.play().catch(() => {});
  const stream = new MediaStream([track.mediaStreamTrack]);
  const src = ctx.createMediaStreamSource(stream);
  const analyser = ctx.createAnalyser();
  analyser.fftSize = 2048;
  const gain = ctx.createGain();
  gain.gain.value = 0; // analysis only: never play the remote audio out loud
  src.connect(analyser);
  analyser.connect(gain);
  gain.connect(ctx.destination);
  const buf = new Float32Array(analyser.fftSize);
  const rec = { kind: 'audio', msTrack: track.mediaStreamTrack, rmsSamples: [], lastRms: 0, audioEl };
  state.remoteAudio.set(identity, rec);
  rec.timer = setInterval(() => {
    analyser.getFloatTimeDomainData(buf);
    let sum = 0;
    for (let i = 0; i < buf.length; i++) sum += buf[i] * buf[i];
    rec.lastRms = Math.sqrt(sum / buf.length);
    rec.rmsSamples.push(rec.lastRms);
    if (rec.rmsSamples.length > 480) rec.rmsSamples.shift();
  }, 50);
}

function startVideoMeter(track, identity) {
  const video = document.createElement('video');
  video.autoplay = true;
  video.muted = true;
  video.playsInline = true;
  video.width = 320;
  video.height = 240;
  document.body.appendChild(video);
  track.attach(video);
  video.play().catch(() => {});
  const canvas = document.createElement('canvas');
  canvas.width = 64;
  canvas.height = 48;
  const c2d = canvas.getContext('2d', { willReadFrequently: true });
  const rec = { kind: 'video', msTrack: track.mediaStreamTrack, video, frames: 0, nonBlackFrames: 0, lastMean: 0, lastMax: 0 };
  state.remoteVideo.set(identity, rec);
  rec.timer = setInterval(() => {
    if (video.readyState < 2) return;
    try {
      c2d.drawImage(video, 0, 0, canvas.width, canvas.height);
      const data = c2d.getImageData(0, 0, canvas.width, canvas.height).data;
      let sum = 0;
      let max = 0;
      for (let i = 0; i < data.length; i += 4) {
        const v = (data[i] + data[i + 1] + data[i + 2]) / 3;
        sum += v;
        if (v > max) max = v;
      }
      rec.frames += 1;
      rec.lastMean = sum / (data.length / 4);
      rec.lastMax = max;
      if (max > 8) rec.nonBlackFrames += 1;
    } catch {
      /* drawImage can throw for a frame or two right after attach */
    }
  }, 100);
}

function stopMeters() {
  for (const rec of state.remoteAudio.values()) clearInterval(rec.timer);
  for (const rec of state.remoteVideo.values()) clearInterval(rec.timer);
  state.remoteAudio.clear();
  state.remoteVideo.clear();
}

// Attach the measurement/observation handlers to a fresh Room. Both the plain
// and E2EE join paths go through this so media behaviour is identical.
function wireRoom(room) {
  room
    .on(RoomEvent.TrackSubscribed, (track, pub, participant) => {
      pushEvent({ ev: 'TrackSubscribed', kind: track.kind, identity: participantIdentity(participant), sid: track.sid });
      if (track.kind === Track.Kind.Audio) startAudioMeter(track, participant.identity);
      if (track.kind === Track.Kind.Video) startVideoMeter(track, participant.identity);
    })
    .on(RoomEvent.TrackUnsubscribed, (track, pub, participant) => {
      pushEvent({ ev: 'TrackUnsubscribed', kind: track.kind, identity: participantIdentity(participant) });
    })
    .on(RoomEvent.ParticipantConnected, (p) => pushEvent({ ev: 'ParticipantConnected', identity: participantIdentity(p) }))
    .on(RoomEvent.ParticipantDisconnected, (p) => pushEvent({ ev: 'ParticipantDisconnected', identity: participantIdentity(p) }))
    .on(RoomEvent.ParticipantEncryptionStatusChanged, (enabled, p) => {
      const identity = participantIdentity(p);
      if (identity) state.encStatus.set(identity, enabled);
      pushEvent({ ev: 'ParticipantEncryptionStatusChanged', enabled, identity });
    })
    .on(RoomEvent.EncryptionError, (e, id) => {
      const identity = participantIdentity(id);
      // Count decryption failures (wrong-key test evidence) without logging keys.
      if (identity) state.encStatus.set(`error:${identity}`, true);
      pushEvent({ ev: 'EncryptionError', message: String(e), identity });
    })
    .on(RoomEvent.TrackMuted, (pub, p) => pushEvent({ ev: 'TrackMuted', kind: pub && pub.kind, identity: participantIdentity(p) }))
    .on(RoomEvent.TrackUnmuted, (pub, p) => {
      const identity = participantIdentity(p);
      pushEvent({ ev: 'TrackUnmuted', kind: pub && pub.kind, identity });
      // Some remote video tracks start muted ("could not restart track") and
      // need a fresh play() once the SDK unmutes them.
      const rec = identity ? state.remoteVideo.get(identity) : null;
      if (rec && rec.video) rec.video.play().catch(() => {});
    })
    .on(RoomEvent.Reconnecting, () => pushEvent({ ev: 'Reconnecting' }))
    .on(RoomEvent.Reconnected, () => pushEvent({ ev: 'Reconnected' }))
    .on(RoomEvent.Disconnected, (reason) =>
      pushEvent({ ev: 'Disconnected', reason: reason === undefined ? null : String(reason) }),
    );
}

function roomSummary() {
  const room = state.room;
  return {
    state: room ? room.state : 'none',
    localIdentity: room ? room.localParticipant.identity : null,
    localE2EE: room ? room.localParticipant.isE2EEEnabled === true || room.isE2EEEnabled === true : false,
    participants: room
      ? Array.from(room.remoteParticipants.values()).map((p) => ({
          identity: p.identity,
          isEncrypted: p.isEncrypted,
          tracks: Array.from(p.trackPublications.values()).map((pub) => ({
            kind: pub.kind,
            subscribed: pub.isSubscribed,
            source: pub.source,
          })),
        }))
      : [],
  };
}

function metricSnapshot() {
  const audio = {};
  for (const [identity, rec] of state.remoteAudio.entries()) {
    const samples = rec.rmsSamples.slice(-40);
    audio[identity] = {
      samples: rec.rmsSamples.length,
      meanRms: samples.length ? samples.reduce((a, b) => a + b, 0) / samples.length : 0,
      lastRms: rec.lastRms,
      readyState: rec.msTrack.readyState,
    };
  }
  const video = {};
  for (const [identity, rec] of state.remoteVideo.entries()) {
    video[identity] = {
      frames: rec.frames,
      nonBlackFrames: rec.nonBlackFrames,
      lastMean: rec.lastMean,
      lastMax: rec.lastMax,
      readyState: rec.video.readyState,
      currentTime: rec.video.currentTime,
      msReadyState: rec.msTrack.readyState,
    };
  }
  return { audio, video };
}

function e2eeStatus() {
  const room = state.room;
  const participants = {};
  for (const [identity, enabled] of state.encStatus.entries()) participants[identity] = enabled;
  return {
    roomE2EE: room ? room.isE2EEEnabled === true : false,
    localE2EE: room
      ? room.localParticipant.isE2EEEnabled === true || room.isE2EEEnabled === true
      : false,
    participants,
  };
}

async function joinInternal({ url, token, keyB64 = null, e2ee = false }) {
  state.joins += 1;
  const room = new Room({
    adaptiveStream: false,
    dynacast: false,
    ...(e2ee
      ? {
          encryption: {
            keyProvider: (() => {
              state.keyProvider = new ExternalE2EEKeyProvider();
              return state.keyProvider;
            })(),
            worker: new Worker('/sdk/livekit-client.e2ee.worker.mjs', { type: 'module' }),
          },
        }
      : {}),
  });
  state.room = room;
  wireRoom(room);
  if (e2ee) {
    // Base64URL(no padding) of the 32-byte MLS call key: the shared-key string
    // encoding docs/calls/E2EE.md В§7.2 specifies for a portable KeyProvider.
    await state.keyProvider.setKey(keyB64);
  }
  await room.connect(url, token);
  if (e2ee) {
    // livekit-client 2.x: the room-level E2EE extension must be switched on
    // explicitly; media published before this point would not be encrypted.
    await room.setE2EEEnabled(true);
    state.encStatus.set(room.localParticipant.identity, room.localParticipant.isE2EEEnabled === true);
    pushEvent({ ev: 'E2EEEnabled', localE2EE: room.localParticipant.isE2EEEnabled });
  }
  pushEvent({ ev: e2ee ? 'Joined' : 'JoinedPlain', room: room.name, identity: room.localParticipant.identity });
  return roomSummary();
}

window.__h = {
  async join({ url, token, keyB64, e2ee = true }) {
    return joinInternal({ url, token, keyB64, e2ee });
  },

  // Join without E2EE: plain media phase and token-enforcement negatives.
  async joinPlain({ url, token }) {
    return joinInternal({ url, token, e2ee: false });
  },

  async publish({ audio = true, video = true }) {
    const published = [];
    if (audio) {
      const track = await createLocalAudioTrack({ echoCancellation: false, noiseSuppression: false, autoGainControl: false });
      await state.room.localParticipant.publishTrack(track);
      published.push('audio');
    }
    if (video) {
      const track = await createLocalVideoTrack({ resolution: { width: 320, height: 240, frameRate: 15 }, facingMode: 'user' });
      await state.room.localParticipant.publishTrack(track);
      published.push('video');
    }
    pushEvent({ ev: 'Published', tracks: published, e2ee: state.room.localParticipant.isE2EEEnabled === true });
    return published;
  },

  // Try to publish and report the failure instead of throwing across evaluate().
  async tryPublish({ audio = true, video = true }) {
    try {
      const tracks = await window.__h.publish({ audio, video });
      return { ok: true, tracks };
    } catch (e) {
      return { ok: false, error: String(e && e.message ? e.message : e) };
    }
  },

  summary: roomSummary,
  metrics: metricSnapshot,
  events: () => state.events.slice(),
  e2eeStatus,

  async disconnect() {
    stopMeters();
    if (state.room) {
      await state.room.disconnect();
      state.room = null;
    }
    pushEvent({ ev: 'Left' });
  },
};

