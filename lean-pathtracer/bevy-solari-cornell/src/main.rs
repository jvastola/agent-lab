use bevy::{
    camera::CameraMainTextureUsages,
    prelude::*,
    render::render_resource::TextureUsages,
    solari::{prelude::{RaytracingMesh3d, SolariLighting, SolariPlugins}},
};

fn main() {
    App::new()
        .add_plugins((DefaultPlugins, SolariPlugins))
        .add_systems(Startup, setup)
        .run();
}

fn setup(
    mut commands: Commands,
    mut meshes: ResMut<Assets<Mesh>>,
    mut materials: ResMut<Assets<StandardMaterial>>,
) {
    let box_mesh = meshes.add(Cuboid::new(1.0, 1.0, 1.0));
    let sphere_mesh = meshes.add(Sphere::new(1.0).mesh().uv(48, 32));

    let red = materials.add(Color::srgb(0.75, 0.25, 0.25));
    let blue = materials.add(Color::srgb(0.25, 0.25, 0.75));
    let white = materials.add(Color::srgb(0.75, 0.75, 0.75));
    let dark = materials.add(Color::srgb(0.1, 0.1, 0.1));
    let mirror = materials.add(StandardMaterial {
        base_color: Color::srgb(0.95, 0.95, 0.95),
        metallic: 1.0,
        perceptual_roughness: 0.0,
        ..default()
    });
    let matte = materials.add(StandardMaterial {
        base_color: Color::srgb(0.75, 0.75, 0.75),
        perceptual_roughness: 1.0,
        ..default()
    });
    // Cornell scene's disk emitter, represented as a thin emissive mesh because
    // Solari currently samples emissive meshes and directional/environment light.
    let emitter = materials.add(StandardMaterial {
        base_color: Color::WHITE,
        emissive: LinearRgba::rgb(12.0, 12.0, 12.0),
        ..default()
    });

    // A shared cube mesh represents the six diffuse room planes. Their inner
    // faces line up with the source scene's x=[0,100], y=[0,80], z=[0,170].
    spawn_box(&mut commands, &box_mesh, red, Vec3::new(-0.25, 40.0, 85.0), Vec3::new(0.5, 80.0, 170.0));
    spawn_box(&mut commands, &box_mesh, blue, Vec3::new(100.25, 40.0, 85.0), Vec3::new(0.5, 80.0, 170.0));
    spawn_box(&mut commands, &box_mesh, white, Vec3::new(50.0, 40.0, -0.25), Vec3::new(100.0, 80.0, 0.5));
    spawn_box(&mut commands, &box_mesh, dark, Vec3::new(50.0, 40.0, 170.25), Vec3::new(100.0, 80.0, 0.5));
    spawn_box(&mut commands, &box_mesh, white, Vec3::new(50.0, -0.25, 85.0), Vec3::new(100.0, 0.5, 170.0));
    spawn_box(&mut commands, &box_mesh, white, Vec3::new(50.0, 80.25, 85.0), Vec3::new(100.0, 0.5, 170.0));

    // Source scene: one mirror sphere and one matte sphere.
    spawn_sphere(&mut commands, &sphere_mesh, mirror, Vec3::new(30.0, 16.0, 60.0), 16.0);
    spawn_sphere(&mut commands, &sphere_mesh, matte, Vec3::new(72.0, 14.0, 95.0), 14.0);
    spawn_box(&mut commands, &box_mesh, emitter, Vec3::new(50.0, 79.7, 80.0), Vec3::new(31.1, 0.2, 31.1));

    commands.spawn((
        Camera3d::default(),
        CameraMainTextureUsages::default().with(TextureUsages::STORAGE_BINDING),
        Msaa::Off,
        Transform::from_xyz(50.0, 40.0, 160.0).looking_at(Vec3::new(50.0, 40.0, 80.0), Vec3::Y),
        SolariLighting::default(),
    ));
}

fn spawn_box(
    commands: &mut Commands,
    mesh: &Handle<Mesh>,
    material: Handle<StandardMaterial>,
    translation: Vec3,
    scale: Vec3,
) {
    commands.spawn((
        Mesh3d(mesh.clone()),
        RaytracingMesh3d(mesh.clone()),
        MeshMaterial3d(material),
        Transform::from_translation(translation).with_scale(scale),
    ));
}

fn spawn_sphere(
    commands: &mut Commands,
    mesh: &Handle<Mesh>,
    material: Handle<StandardMaterial>,
    translation: Vec3,
    radius: f32,
) {
    commands.spawn((
        Mesh3d(mesh.clone()),
        RaytracingMesh3d(mesh.clone()),
        MeshMaterial3d(material),
        Transform::from_translation(translation).with_scale(Vec3::splat(radius)),
    ));
}

