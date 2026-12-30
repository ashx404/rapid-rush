use std::collections::HashMap;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use tokio::sync::{broadcast, RwLock};

use crate::protocol::{PlayerInfo, RoomPhase, ServerMessage, Standing};

pub const COURSE_LENGTH: f32 = 1600.0;
pub const MAX_PLAYERS_PER_ROOM: usize = 8;

#[derive(Debug)]
pub struct Room {
    pub code: String,
    pub river_seed: u64,
    pub phase: RoomPhase,
    pub players: HashMap<String, PlayerInfo>,
    pub tx: broadcast::Sender<String>,
    pub finished_count: u8,
}

impl Room {
    pub fn new(code: String) -> Self {
        let (tx, _) = broadcast::channel(256);
        Self {
            code,
            river_seed: generate_seed(),
            phase: RoomPhase::Lobby,
            players: HashMap::new(),
            tx,
            finished_count: 0,
        }
    }

    pub fn sorted_players(&self) -> Vec<PlayerInfo> {
        let mut list: Vec<PlayerInfo> = self.players.values().cloned().collect();
        list.sort_by_key(|p| p.slot);
        list
    }

    pub fn next_slot(&self) -> u8 {
        let used: Vec<u8> = self.players.values().map(|p| p.slot).collect();
        for s in 0..MAX_PLAYERS_PER_ROOM as u8 {
            if !used.contains(&s) {
                return s;
            }
        }
        0
    }

    pub fn broadcast(&self, msg: &ServerMessage) {
        if let Ok(json) = serde_json::to_string(msg) {
            let _ = self.tx.send(json);
        }
    }

    pub fn broadcast_snapshot(&self) {
        self.broadcast(&ServerMessage::RoomSnapshot {
            room_code: self.code.clone(),
            river_seed: self.river_seed,
            course_length: COURSE_LENGTH,
            phase: self.phase,
            players: self.sorted_players(),
        });
    }

    pub fn build_standings(&self) -> Vec<Standing> {
        let mut list: Vec<PlayerInfo> = self.players.values().cloned().collect();
        list.sort_by(|a, b| match (a.finish_time_ms, b.finish_time_ms) {
            (Some(ta), Some(tb)) => ta.cmp(&tb),
            (Some(_), None) => std::cmp::Ordering::Less,
            (None, Some(_)) => std::cmp::Ordering::Greater,
            (None, None) => b
                .progress
                .partial_cmp(&a.progress)
                .unwrap_or(std::cmp::Ordering::Equal),
        });
        list.into_iter()
            .enumerate()
            .map(|(i, p)| Standing {
                player_id: p.id,
                name: p.name,
                color: p.color,
                time_ms: p.finish_time_ms,
                place: (i + 1) as u8,
                progress: p.progress,
            })
            .collect()
    }
}

#[derive(Clone, Default)]
pub struct AppState {
    pub rooms: Arc<RwLock<HashMap<String, Arc<RwLock<Room>>>>>,
}

impl AppState {
    pub fn new() -> Self {
        Self {
            rooms: Arc::new(RwLock::new(HashMap::new())),
        }
    }

    /// Finds an open public room in Lobby phase or creates a new one,
    /// or joins/creates the requested room code.
    pub async fn get_or_create_room(&self, requested_code: Option<String>) -> Arc<RwLock<Room>> {
        let mut rooms = self.rooms.write().await;

        if let Some(raw_code) = requested_code {
            let code = sanitize_room_code(&raw_code);
            if !code.is_empty() {
                if let Some(existing) = rooms.get(&code) {
                    return existing.clone();
                }
                let room = Arc::new(RwLock::new(Room::new(code.clone())));
                rooms.insert(code, room.clone());
                return room;
            }
        }

        // Quick-play: look for an existing public room in Lobby with space
        for room_arc in rooms.values() {
            let r = room_arc.read().await;
            if r.phase == RoomPhase::Lobby && r.players.len() < MAX_PLAYERS_PER_ROOM {
                return room_arc.clone();
            }
        }

        // Create a fresh public room
        let code = format!("RAPIDS-{:03}", (generate_seed() % 900) + 100);
        let room = Arc::new(RwLock::new(Room::new(code.clone())));
        rooms.insert(code, room.clone());
        room
    }

    pub async fn cleanup_empty_room(&self, code: &str) {
        let mut rooms = self.rooms.write().await;
        let should_remove = if let Some(room_arc) = rooms.get(code) {
            room_arc.read().await.players.is_empty()
        } else {
            false
        };
        if should_remove {
            rooms.remove(code);
        }
    }
}

pub fn generate_seed() -> u64 {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(42);
    // SplitMix64 mix
    let mut z = nanos.wrapping_add(0x9e37_79b9_7f4a_7c15);
    z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    (z ^ (z >> 31)) & 0x000F_FFFF // keep clean JS-safe integer range
}

fn sanitize_room_code(raw: &str) -> String {
    raw.trim()
        .to_uppercase()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-')
        .take(16)
        .collect()
}
