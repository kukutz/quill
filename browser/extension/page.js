// Runs among the page's own scripts, before them, and tells content.js two
// things: whether the page has a live WebRTC connection with sound, and
// whether it took the microphone. That is enough to tell a call on a site
// nobody wrote rules for. Nothing of the call itself is touched or kept.
(() => {
  if (window.RTCPeerConnection?.quill || !window.RTCPeerConnection) return
  const connections = new Set()
  const microphones = new Set()
  let ever = false
  let said = ''

  const tell = again => {
    let connected = false
    for (const connection of connections) {
      if (connection.connectionState === 'closed') connections.delete(connection)
      else if (connection.connectionState === 'connected' && connection.getReceivers().some(one => one.track?.kind === 'audio' && one.track.readyState === 'live')) connected = true
    }
    for (const track of microphones) if (track.readyState === 'ended') microphones.delete(track)
    ever ||= connected
    const state = JSON.stringify({ connected, ever, mic: microphones.size > 0 })
    if (state === said && !again) return
    said = state
    document.dispatchEvent(new CustomEvent('quill-rtc', { detail: state }))
  }

  window.RTCPeerConnection = new Proxy(window.RTCPeerConnection, {
    construct(target, args, as) {
      const connection = Reflect.construct(target, args, as)
      connections.add(connection)
      return connection
    },
    get: (target, key) => (key === 'quill' ? true : Reflect.get(target, key)),
  })

  const devices = window.MediaDevices?.prototype
  if (devices?.getUserMedia) {
    devices.getUserMedia = new Proxy(devices.getUserMedia, {
      apply(target, self, args) {
        const result = Reflect.apply(target, self, args)
        result.then(stream => stream.getAudioTracks().forEach(track => microphones.add(track)), () => {})
        return result
      },
    })
  }

  setInterval(tell, 1000)
  document.addEventListener('quill-ask', () => tell(true))
})()
