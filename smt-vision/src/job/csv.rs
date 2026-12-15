use crate::job::Placement;
use std::path::Path;

/// بارگذاری ساده pickandplace.csv
/// فرمت مورد انتظار: RefDes,PartID,X,Y,Rotation,Side
pub fn load_pick_and_place(path: impl AsRef<Path>) -> Result<Vec<Placement>, csv::Error> {
    let mut rdr = csv::ReaderBuilder::new()
        .has_headers(true)
        .from_path(path)?;

    let mut placements = Vec::new();
    for result in rdr.records() {
        let record = result?;
        if record.len() < 6 {
            continue;
        }
        placements.push(Placement {
            ref_des: record[0].to_string(),
            part_id: record[1].to_string(),
            x_mm: record[2].parse().unwrap_or(0.0),
            y_mm: record[3].parse().unwrap_or(0.0),
            rotation_deg: record[4].parse().unwrap_or(0.0),
            side: record[5].to_string(),
        });
    }
    Ok(placements)
}
