use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RoomPhase {
    Lobby,
    Countdown,
    Racing,
    Finished,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlayerInfo {
    pub id: String,
    pub name: String,
    pub color: String,
    pub slot: u8,
    pub ready: bool,
    pub finished: bool,
    pub finish_time_ms: Option<u64>,
    pub place: Option<u8>,
    pub progress: f32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Standing {
    pub player_id: String,
    pub name: String,
    pub color: String,
    pub time_ms: Option<u64>,
    pub place: u8,
    pub progress: f32,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ClientMessage {
    Join {
        name: String,
        color: String,
        room_code: Option<String>,
    },
    Ready {
        ready: bool,
    },
    StartRace {
        ai_count: Option<u8>,
    },
    StateUpdate {
        x: f32,
        y: f32,
        z: f32,
        yaw: f32,
        pitch: f32,
        roll: f32,
        speed: f32,
        paddle_phase: f32,
        boosting: bool,
        progress: f32,
    },
    Finish {
        time_ms: u64,
    },
    RestartRace,
}

#[derive(Debug, Clone, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ServerMessage {
    Welcome {
        player_id: String,
        room_code: String,
        river_seed: u64,
        course_length: f32,
        phase: RoomPhase,
        players: Vec<PlayerInfo>,
    },
    RoomSnapshot {
        room_code: String,
        river_seed: u64,
        course_length: f32,
        phase: RoomPhase,
        players: Vec<PlayerInfo>,
    },
    Countdown {
        seconds: u8,
    },
    RaceStarted {
        ai_count: u8,
    },
    PlayerState {
        player_id: String,
        x: f32,
        y: f32,
        z: f32,
        yaw: f32,
        pitch: f32,
        roll: f32,
        speed: f32,
        paddle_phase: f32,
        boosting: bool,
        progress: f32,
    },
    PlayerFinished {
        player_id: String,
        name: String,
        time_ms: u64,
        place: u8,
    },
    RaceFinished {
        standings: Vec<Standing>,
    },
    Error {
        message: String,
    },
}
