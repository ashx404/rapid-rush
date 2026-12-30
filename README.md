# Rapid Rush — 3D Multiplayer Kayak Racing

A real-time multiplayer 3D whitewater kayak racing web app powered by a **Rust (Axum + Tokio + WebSockets)** backend and **Three.js + custom GLSL water shaders** frontend.

## Features
- **Custom Animated River Water Shader**: Flowing turquoise-to-emerald water, Fresnel sky reflections, sunlit specular sparkles, and whitewater foam along riverbanks and rapids.
- **Deterministic Shared Alpine Canyon**: Every room shares a server-generated `river_seed` so all players race the exact same winding bends, boulders, pine-lined cliffs, and glowing Boost Gates.
- **Real-Time Rust WebSocket Multiplayer**: Quick Match or custom Room Codes with invite links, synchronized countdowns, 25 Hz state sync, live progress radar, and optional AI rivals.
- **Procedural Web Audio**: Dynamic rushing stream ambience, paddle splashes, boost chimes, and countdown cues.

## Run Locally
```bash
cargo run --release
# Open http://localhost:3000
```
On Windows without MSVC Build Tools:
```powershell
cargo run --target x86_64-pc-windows-gnullvm
```

## Deploy Free on Render
1. Push this folder to a GitHub repository.
2. Go to [render.com](https://render.com) → **New** → **Blueprint** (or **Web Service** using Docker) and connect your repo.
3. Render automatically detects `render.yaml` and `Dockerfile`, builds the Rust binary, and gives you a live HTTPS + WSS URL on the free tier.
