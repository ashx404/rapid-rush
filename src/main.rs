mod game;
mod protocol;

use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::State;
use axum::response::IntoResponse;
use axum::routing::get;
use axum::{Json, Router};
use futures_util::{SinkExt, StreamExt};
use serde_json::json;
use tokio::sync::RwLock;
use tower_http::cors::CorsLayer;
use tower_http::services::ServeDir;
use tracing::{info, warn};
use uuid::Uuid;

use crate::game::{generate_seed, AppState, Room, COURSE_LENGTH, MAX_PLAYERS_PER_ROOM};
use crate::protocol::{ClientMessage, PlayerInfo, RoomPhase, ServerMessage};

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(
            std::env::var("RUST_LOG").unwrap_or_else(|_| "rapid_rush=info,tower_http=info".into()),
        )
        .init();

    let state = AppState::new();
    let static_dir = std::env::var("STATIC_DIR").unwrap_or_else(|_| "static".to_string());

    let app = Router::new()
        .route("/health", get(health))
        .route("/api/rooms", get(list_rooms))
        .route("/ws", get(ws_handler))
        .fallback_service(ServeDir::new(&static_dir).append_index_html_on_directories(true))
        .layer(CorsLayer::permissive())
        .with_state(state);

    let port: u16 = std::env::var("PORT")
        .ok()
        .and_then(|p| p.parse().ok())
        .unwrap_or(3000);
    let addr = SocketAddr::from(([0, 0, 0, 0], port));

    info!("Rapid Rush Rust server listening on http://localhost:{port} (static: {static_dir})");
    let listener = tokio::net::TcpListener::bind(addr)
        .await
        .expect("failed to bind TCP listener");
    axum::serve(listener, app).await.expect("server error");
}

async fn health() -> impl IntoResponse {
    Json(json!({ "status": "ok", "game": "rapid-rush" }))
}

async fn list_rooms(State(state): State<AppState>) -> impl IntoResponse {
    let rooms = state.rooms.read().await;
    let mut list = Vec::new();
    for room_arc in rooms.values() {
        let r = room_arc.read().await;
        list.push(json!({
            "code": r.code,
            "players": r.players.len(),
            "max_players": MAX_PLAYERS_PER_ROOM,
            "phase": r.phase,
        }));
    }
    Json(json!({ "rooms": list }))
}

async fn ws_handler(ws: WebSocketUpgrade, State(state): State<AppState>) -> impl IntoResponse {
    ws.on_upgrade(move |socket| handle_socket(socket, state))
}

async fn handle_socket(socket: WebSocket, state: AppState) {
    let player_id = Uuid::new_v4().to_string()[..8].to_string();
    let (mut ws_tx, mut ws_rx) = socket.split();

    // Wait for initial Join message
    let (room_arc, room_code) = loop {
        match ws_rx.next().await {
            Some(Ok(Message::Text(text))) => {
                if let Ok(ClientMessage::Join {
                    name,
                    color,
                    room_code,
                }) = serde_json::from_str::<ClientMessage>(&text)
                {
                    let clean_name = sanitize_name(&name);
                    let clean_color = sanitize_color(&color);
                    let room_arc = state.get_or_create_room(room_code).await;
                    let code = {
                        let mut room = room_arc.write().await;
                        if room.players.len() >= MAX_PLAYERS_PER_ROOM {
                            let err = serde_json::to_string(&ServerMessage::Error {
                                message: "Room is full".into(),
                            })
                            .unwrap_or_default();
                            let _ = ws_tx.send(Message::Text(err.into())).await;
                            return;
                        }
                        let slot = room.next_slot();
                        room.players.insert(
                            player_id.clone(),
                            PlayerInfo {
                                id: player_id.clone(),
                                name: clean_name,
                                color: clean_color,
                                slot,
                                ready: false,
                                finished: false,
                                finish_time_ms: None,
                                place: None,
                                progress: 0.0,
                            },
                        );

                        let welcome = ServerMessage::Welcome {
                            player_id: player_id.clone(),
                            room_code: room.code.clone(),
                            river_seed: room.river_seed,
                            course_length: COURSE_LENGTH,
                            phase: room.phase,
                            players: room.sorted_players(),
                        };
                        if let Ok(json) = serde_json::to_string(&welcome) {
                            let _ = ws_tx.send(Message::Text(json.into())).await;
                        }
                        room.broadcast_snapshot();
                        room.code.clone()
                    };
                    info!("Player {player_id} joined room {code}");
                    break (room_arc, code);
                }
            }
            Some(Ok(Message::Close(_))) | None => return,
            _ => {}
        }
    };

    // Subscribe to room broadcasts
    let mut rx = { room_arc.read().await.tx.subscribe() };

    let send_task = tokio::spawn(async move {
        while let Ok(msg) = rx.recv().await {
            if ws_tx.send(Message::Text(msg.into())).await.is_err() {
                break;
            }
        }
    });

    // Receive loop
    while let Some(Ok(msg)) = ws_rx.next().await {
        match msg {
            Message::Text(text) => {
                match serde_json::from_str::<ClientMessage>(&text) {
                    Ok(ClientMessage::Ready { ready }) => {
                        let mut room = room_arc.write().await;
                        if let Some(p) = room.players.get_mut(&player_id) {
                            p.ready = ready;
                        }
                        room.broadcast_snapshot();
                    }
                    Ok(ClientMessage::StartRace { ai_count }) => {
                        let should_start = {
                            let mut room = room_arc.write().await;
                            if room.phase == RoomPhase::Lobby {
                                room.phase = RoomPhase::Countdown;
                                room.finished_count = 0;
                                for p in room.players.values_mut() {
                                    p.finished = false;
                                    p.finish_time_ms = None;
                                    p.place = None;
                                    p.progress = 0.0;
                                }
                                room.broadcast_snapshot();
                                true
                            } else {
                                false
                            }
                        };
                        if should_start {
                            let ai = ai_count.unwrap_or(2).min(5);
                            spawn_countdown(room_arc.clone(), ai);
                        }
                    }
                    Ok(ClientMessage::StateUpdate {
                        x,
                        y,
                        z,
                        yaw,
                        pitch,
                        roll,
                        speed,
                        paddle_phase,
                        boosting,
                        progress,
                    }) => {
                        let mut room = room_arc.write().await;
                        if let Some(p) = room.players.get_mut(&player_id) {
                            p.progress = progress.clamp(0.0, 1.0);
                        }
                        room.broadcast(&ServerMessage::PlayerState {
                            player_id: player_id.clone(),
                            x,
                            y,
                            z,
                            yaw,
                            pitch,
                            roll,
                            speed,
                            paddle_phase,
                            boosting,
                            progress,
                        });
                    }
                    Ok(ClientMessage::Finish { time_ms }) => {
                        let mut room = room_arc.write().await;
                        if room.phase == RoomPhase::Racing {
                            let next_place = room.finished_count + 1;
                            let mut finished_info = None;
                            if let Some(p) = room.players.get_mut(&player_id) {
                                if !p.finished {
                                    p.finished = true;
                                    p.finish_time_ms = Some(time_ms);
                                    p.place = Some(next_place);
                                    p.progress = 1.0;
                                    finished_info = Some((p.name.clone(), next_place));
                                }
                            }
                            if let Some((name, place)) = finished_info {
                                room.finished_count = place;
                                room.broadcast(&ServerMessage::PlayerFinished {
                                    player_id: player_id.clone(),
                                    name,
                                    time_ms,
                                    place,
                                });
                                let all_done = room.players.values().all(|p| p.finished);
                                if all_done {
                                    room.phase = RoomPhase::Finished;
                                    let standings = room.build_standings();
                                    room.broadcast(&ServerMessage::RaceFinished { standings });
                                }
                                room.broadcast_snapshot();
                            }
                        }
                    }
                    Ok(ClientMessage::RestartRace) => {
                        let mut room = room_arc.write().await;
                        room.phase = RoomPhase::Lobby;
                        room.river_seed = generate_seed();
                        room.finished_count = 0;
                        for p in room.players.values_mut() {
                            p.ready = false;
                            p.finished = false;
                            p.finish_time_ms = None;
                            p.place = None;
                            p.progress = 0.0;
                        }
                        room.broadcast_snapshot();
                    }
                    Ok(ClientMessage::Join { .. }) => {}
                    Err(e) => {
                        warn!("Invalid WS message from {player_id}: {e}");
                    }
                }
            }
            Message::Close(_) => break,
            _ => {}
        }
    }

    // Cleanup on disconnect
    send_task.abort();
    {
        let mut room = room_arc.write().await;
        room.players.remove(&player_id);
        room.broadcast_snapshot();
    }
    state.cleanup_empty_room(&room_code).await;
    info!("Player {player_id} left room {room_code}");
}

fn spawn_countdown(room_arc: Arc<RwLock<Room>>, ai_count: u8) {
    tokio::spawn(async move {
        for sec in (1..=3).rev() {
            {
                let room = room_arc.read().await;
                if room.phase != RoomPhase::Countdown {
                    return;
                }
                room.broadcast(&ServerMessage::Countdown { seconds: sec });
            }
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
        let mut room = room_arc.write().await;
        if room.phase == RoomPhase::Countdown {
            room.phase = RoomPhase::Racing;
            room.broadcast(&ServerMessage::RaceStarted { ai_count });
            room.broadcast_snapshot();
        }
    });
}

fn sanitize_name(raw: &str) -> String {
    let trimmed: String = raw
        .trim()
        .chars()
        .filter(|c| !c.is_control())
        .take(18)
        .collect();
    if trimmed.is_empty() {
        "Paddler".to_string()
    } else {
        trimmed
    }
}

fn sanitize_color(raw: &str) -> String {
    let c = raw.trim();
    if c.starts_with('#') && (c.len() == 7 || c.len() == 4) && c[1..].chars().all(|ch| ch.is_ascii_hexdigit()) {
        c.to_string()
    } else {
        "#ff5e3a".to_string()
    }
}
