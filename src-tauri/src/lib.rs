use serde::{Deserialize, Serialize};

#[derive(Debug, Serialize, Deserialize)]
pub struct CommandResult {
    pub success: bool,
    pub message: String,
}

#[tauri::command]
async fn jog_axis(axis: String, mm: f64) -> Result<CommandResult, String> {
    let url = format!("http://localhost:8080/api/jog?axis={}&mm={}", axis, mm);
    let client = reqwest::Client::new();
    let resp = client.post(&url).send().await.map_err(|e| e.to_string())?;
    Ok(CommandResult {
        success: resp.status().is_success(),
        message: format!("Jogged {} by {} mm", axis, mm),
    })
}

#[tauri::command]
async fn move_to(x: f64, y: f64) -> Result<CommandResult, String> {
    let url = format!("http://localhost:8080/api/moveto?x={}&y={}", x, y);
    let client = reqwest::Client::new();
    let resp = client.post(&url).send().await.map_err(|e| e.to_string())?;
    Ok(CommandResult {
        success: resp.status().is_success(),
        message: format!("Moved to X: {}, Y: {}", x, y),
    })
}

#[tauri::command]
async fn emergency_stop() -> Result<CommandResult, String> {
    let url = "http://localhost:8080/api/stop";
    let client = reqwest::Client::new();
    let resp = client.post(url).send().await.map_err(|e| e.to_string())?;
    Ok(CommandResult {
        success: resp.status().is_success(),
        message: "Emergency stop issued".into(),
    })
}

#[tauri::command]
async fn head_z(nozzle: u8, steps: i32) -> Result<CommandResult, String> {
    let url = format!("http://localhost:8080/api/head/z?nozzle={}&steps={}", nozzle, steps);
    let client = reqwest::Client::new();
    let resp = client.post(&url).send().await.map_err(|e| e.to_string())?;
    Ok(CommandResult {
        success: resp.status().is_success(),
        message: format!("Head Z nozzle {} moved {} steps", nozzle, steps),
    })
}

#[tauri::command]
async fn head_valve(nozzle: u8, valve_type: String, state: u8) -> Result<CommandResult, String> {
    let url = format!("http://localhost:8080/api/head/valve?nozzle={}&type={}&state={}", nozzle, valve_type, state);
    let client = reqwest::Client::new();
    let resp = client.post(&url).send().await.map_err(|e| e.to_string())?;
    Ok(CommandResult {
        success: resp.status().is_success(),
        message: format!("Nozzle {} {} valve set to {}", nozzle, valve_type, state),
    })
}

#[tauri::command]
async fn feeder_advance(id: u8, interval: u32) -> Result<CommandResult, String> {
    let url = format!("http://localhost:8080/api/feeder/advance?id={}&interval={}", id, interval);
    let client = reqwest::Client::new();
    let resp = client.post(&url).send().await.map_err(|e| e.to_string())?;
    Ok(CommandResult {
        success: resp.status().is_success(),
        message: format!("Feeder {} advanced", id),
    })
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .invoke_handler(tauri::generate_handler![
            jog_axis,
            move_to,
            emergency_stop,
            head_z,
            head_valve,
            feeder_advance
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
