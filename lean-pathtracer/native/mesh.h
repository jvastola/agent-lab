// Triangle-mesh path, Phase 6 (C backend only).
// A single mesh slot mixed with the analytic primitives: closest-hit and
// shadow-ray traversal run over a binned-SAH BVH built here in native code.
// Metal keeps the analytic path; a Metal port would upload the same node
// layout (10 floats/node, see mesh_export) and run the same traversal.
#pragma once

// Replace any existing mesh. `verts`: 3*nv floats; `tris`: 3*nt indices;
// `nrm`: 3*nv per-vertex normals for smooth shading, or NULL for flat facets;
// `col`: diffuse rgb; `mirror`: 0 diffuse, 1 mirror. Copies the data.
void mesh_clear(void);
int mesh_set(const float *verts, int nv, const int *tris, int nt,
             const float *nrm, const float *col, int mirror);

// Build the BVH (binned SAH). Returns build time in milliseconds, or < 0 if
// there is no mesh. Safe to call repeatedly (rebuilds from scratch).
double mesh_build(void);

int mesh_tri_count(void);
int mesh_node_count(void);

// Export nodes as 10 floats each:
// mn xyz, mx xyz, left, right, start, count (leaf iff left < 0).
// Returns nodes written, or -1 when no BVH exists.
int mesh_export(float *out, int cap);

// Closest hit: if a triangle is nearer than `*tBest`, update `*tBest` and
// `nOut` (geometric normal, unflipped) and return 1; else return 0.
int mesh_hit(const float o[3], const float d[3], float *tBest, float nOut[3]);

// Any-hit within (1e-3, maxT): 1 occluded, 0 clear.
int mesh_occluded(const float o[3], const float d[3], float maxT);

void mesh_material(float *colOut, int *mirrorOut);

double mesh_build_ms(void);
