mod frost;
mod liquid;
mod liquid_rig;
mod scene;
mod seed;
mod targets;

pub use frost::{FROST_DESCRIPTOR, FROST_PARAMETERS, FROST_SEED, FrostScene};
pub use liquid_rig::DESCRIPTOR as LIQUID_DESCRIPTOR;
pub use scene::{SCENE_DESCRIPTORS, Scene, SceneOutput, create_scene, descriptor};
pub fn liquid_defaults() -> (u64, still_core::SceneParameters) {
    liquid_rig::content("builtin.afterglow").expect("registered liquid defaults")
}
