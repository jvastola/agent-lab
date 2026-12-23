# Ablation report

Base: `--data data-v3 --preset tiny --max-iters 1200 --warmup 100 --eval-every 1200 --eval-iters 10 --dropout 0.0 --mix chat=0.40,code=0.10,history=0.12,godot=0.08,rust=0.08,lean=0.08,docs=0.09,c=0.05`. Score = mix-weighted bits/char on fixed held-out windows (lower is better).
Baseline 1.6162 over 3 seeds, noise band ±0.0031; baseline after int4 rounding 1.6200.

| experiment | runs | score | Δ vs baseline | verdict | agent-only | int4 | Δ int4 | params | min | prediction |
|---|---:|---:|---:|---|---:|---:|---:|---:|---:|---|
| baseline | 3 | 1.6162 | +0.0000 | — | — | 1.6200 | +0.0000 | 7.34M | 10.6 | — |
| 2x_tokens | 1 | 1.4165 | -0.1997 | **better** | — | 1.4232 | -0.1967 | 7.34M | 12.0 | better, by more than any single trick below |
| dropout_0.1 | 1 | 1.6573 | +0.0411 | worse | — | 1.6595 | +0.0395 | 7.34M | 15.8 | worse |
| adamw_lr2e-3 | 1 | 1.5341 | -0.0821 | **better** | — | 1.5376 | -0.0824 | 7.34M | 6.0 | within noise or better |
| adamw_lr5e-4 | 1 | 1.7716 | +0.1554 | worse | — | 1.7765 | +0.1565 | 7.34M | 7.2 | worse (short budgets favour higher LR) |
| muon | 1 | 1.3603 | -0.2559 | **better** | — | 1.3809 | -0.2391 | 7.34M | 6.4 | better than the best AdamW |
| muon_lr0.04 | 1 | 1.3468 | -0.2694 | **better** | — | 1.3650 | -0.2550 | 7.34M | 9.4 | within noise of muon |
| muon_lr0.01 | 1 | 1.4516 | -0.1646 | **better** | — | 1.4664 | -0.1535 | 7.34M | 6.4 | within noise of muon or worse |
| lion | 1 | 1.5028 | -0.1134 | **better** | — | 1.5072 | -0.1128 | 7.34M | 8.9 | within noise |
| qk_norm | 1 | 1.5952 | -0.0210 | **better** | — | 1.5993 | -0.0207 | 7.34M | 6.4 | within noise |
| qk_norm_lr3e-3 | 1 | 1.4542 | -0.1620 | **better** | — | 1.4590 | -0.1609 | 7.34M | 9.7 | better |
| relu2 | 1 | 1.5593 | -0.0569 | **better** | — | 1.5652 | -0.0548 | 7.34M | 6.2 | better (small) |
| softcap15 | 1 | 1.6308 | +0.0146 | worse | — | 1.6345 | +0.0145 | 7.34M | 15.8 | within noise |
| untie | 1 | 1.6132 | -0.0030 | within noise | — | 1.6154 | -0.0046 | 11.54M | 6.4 | within noise or worse |
| wsd | 1 | 1.5776 | -0.0386 | **better** | — | 1.5808 | -0.0392 | 7.34M | 17.2 | within noise |
| nanochat_stack | 1 | 1.3517 | -0.2645 | **better** | — | 1.3593 | -0.2607 | 7.34M | 8.4 | better than any single change |
| nanochat_stack_muon | 1 | 1.2165 | -0.3997 | **better** | — | 1.2322 | -0.3878 | 7.34M | 15.2 | best overall |
| mtp1 | 1 | 1.6102 | -0.0060 | **better** | — | 1.6137 | -0.0063 | 7.34M | 10.7 | worse |
| mtp1_w0.1 | 1 | 1.6114 | -0.0047 | **better** | — | 1.6154 | -0.0046 | 7.34M | 33.8 | within noise |
| mtp2 | 1 | 1.6130 | -0.0031 | **better** | — | 1.6167 | -0.0033 | 7.34M | 13.8 | worse than mtp1 |
| qat8 | 1 | 1.6188 | +0.0026 | within noise | — | 1.6216 | +0.0016 | 7.34M | 18.3 | within noise; int8 ≈ fp32 |
| qat4 | 1 | 1.6255 | +0.0093 | worse | — | 1.6258 | +0.0058 | 7.34M | 6.6 | fp32 slightly worse; int4 much better than baseline int4 |
| qat4_late | 1 | 1.6205 | +0.0044 | worse | — | 1.6210 | +0.0010 | 7.34M | 10.1 | fp32 within noise; int4 close to qat4 |
| qat3_late | 1 | 1.6312 | +0.0150 | worse | — | 1.6345 | +0.0145 | 7.34M | 7.1 | int4 column n/a; fp32 within noise |
| qk_gain5 | 1 | 1.6071 | -0.0091 | **better** | 1.4835 | 1.6129 | -0.0070 | 7.34M | 6.5 | better than qk_norm alone |
| leaky_relu2 | 1 | 1.5772 | -0.0390 | **better** | — | 1.5821 | -0.0378 | 7.34M | 7.1 | better than relu2 |
| mlp3x | 1 | 1.6174 | +0.0012 | within noise | 1.4793 | 1.6218 | +0.0018 | 6.82M | 5.6 | within noise (fewer params) |
| parallel_residual | 1 | 1.6063 | -0.0099 | **better** | — | 1.6093 | -0.0107 | 7.34M | 6.3 | within noise |
| recur_1-2x2 | 1 | 1.6280 | +0.0118 | worse | 1.4751 | 1.6312 | +0.0112 | 7.34M | 7.5 | better per parameter, slower per step |
| ema | 1 | 1.6380 | +0.0218 | worse | — | 1.6410 | +0.0211 | 7.34M | 7.1 | better |
| doc_aligned | 1 | 2.3075 | +0.6913 | worse | 2.1290 | 2.3168 | +0.6968 | 7.34M | 5.8 | within noise or better |
| limited_base | 3 | 1.7976 | +0.1814 | worse | 1.7600 | 1.8026 | +0.1826 | 7.34M | 6.3 | — |
| limited_dropout0.1 | 1 | 1.8149 | +0.1987 | worse | 1.7572 | 1.8181 | +0.1981 | 7.34M | 6.2 | better |
| limited_wd0.8 | 1 | 1.8170 | +0.2008 | worse | — | 1.8218 | +0.2019 | 7.34M | 6.1 | better |
| limited_ema | 1 | 1.8027 | +0.1865 | worse | — | 1.8076 | +0.1876 | 7.34M | 5.9 | better |

## Paired vs reference (same seed; reference = baseline unless the experiment sets `compare`)

Δ per seed = experiment − baseline with the same seed. t = mean / (sd/√n); with 3 seeds, |t| > 2.9 is p < 0.05 one-sided. A result is *confirmed* only with ≥ 3 paired seeds.

| experiment | vs | paired seeds | mean Δ | sd | t | status |
|---|---|---:|---:|---:|---:|---|
| 2x_tokens | baseline | 1 | -0.2022 | nan | +nan | 1 seed: run `ablate.py confirm` |
| dropout_0.1 | baseline | 1 | +0.0385 | nan | +nan | 1 seed |
| adamw_lr2e-3 | baseline | 1 | -0.0847 | nan | +nan | 1 seed: run `ablate.py confirm` |
| adamw_lr5e-4 | baseline | 1 | +0.1528 | nan | +nan | 1 seed |
| muon | baseline | 1 | -0.2584 | nan | +nan | 1 seed: run `ablate.py confirm` |
| muon_lr0.04 | baseline | 1 | -0.2719 | nan | +nan | 1 seed: run `ablate.py confirm` |
| muon_lr0.01 | baseline | 1 | -0.1671 | nan | +nan | 1 seed: run `ablate.py confirm` |
| lion | baseline | 1 | -0.1160 | nan | +nan | 1 seed: run `ablate.py confirm` |
| qk_norm | baseline | 1 | -0.0236 | nan | +nan | 1 seed: run `ablate.py confirm` |
| qk_norm_lr3e-3 | baseline | 1 | -0.1646 | nan | +nan | 1 seed: run `ablate.py confirm` |
| relu2 | baseline | 1 | -0.0595 | nan | +nan | 1 seed: run `ablate.py confirm` |
| softcap15 | baseline | 1 | +0.0120 | nan | +nan | 1 seed |
| untie | baseline | 1 | -0.0056 | nan | +nan | 1 seed: run `ablate.py confirm` |
| wsd | baseline | 1 | -0.0412 | nan | +nan | 1 seed: run `ablate.py confirm` |
| nanochat_stack | baseline | 1 | -0.2671 | nan | +nan | 1 seed: run `ablate.py confirm` |
| nanochat_stack_muon | baseline | 1 | -0.4023 | nan | +nan | 1 seed: run `ablate.py confirm` |
| mtp1 | baseline | 1 | -0.0086 | nan | +nan | 1 seed: run `ablate.py confirm` |
| mtp1_w0.1 | baseline | 1 | -0.0073 | nan | +nan | 1 seed: run `ablate.py confirm` |
| mtp2 | baseline | 1 | -0.0057 | nan | +nan | 1 seed: run `ablate.py confirm` |
| qat8 | baseline | 1 | +0.0001 | nan | +nan | 1 seed |
| qat4 | baseline | 1 | +0.0068 | nan | +nan | 1 seed |
| qat4_late | baseline | 1 | +0.0018 | nan | +nan | 1 seed |
| qat3_late | baseline | 1 | +0.0124 | nan | +nan | 1 seed |
| qk_gain5 | baseline | 1 | -0.0116 | nan | +nan | 1 seed: run `ablate.py confirm` |
| leaky_relu2 | baseline | 1 | -0.0416 | nan | +nan | 1 seed: run `ablate.py confirm` |
| mlp3x | baseline | 1 | -0.0014 | nan | +nan | 1 seed: run `ablate.py confirm` |
| parallel_residual | baseline | 1 | -0.0125 | nan | +nan | 1 seed: run `ablate.py confirm` |
| recur_1-2x2 | baseline | 1 | +0.0093 | nan | +nan | 1 seed |
| ema | baseline | 1 | +0.0192 | nan | +nan | 1 seed |
| doc_aligned | baseline | 1 | +0.6888 | nan | +nan | 1 seed |
| limited_base | baseline | 3 | +0.1814 | 0.0053 | +59.6 | confirmed worse |
| limited_dropout0.1 | limited_base | 1 | +0.0186 | nan | +nan | 1 seed |
| limited_wd0.8 | limited_base | 1 | +0.0207 | nan | +nan | 1 seed |
| limited_ema | limited_base | 1 | +0.0064 | nan | +nan | 1 seed |

Per-stream bits/char (mean over runs):

| experiment | c | chat | chat_agent | code | docs | godot | history | lean | rust |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| baseline | 2.541 | 1.256 | — | 1.688 | 1.425 | 1.671 | 1.886 | 2.322 | 1.800 |
| 2x_tokens | 2.300 | 1.089 | — | 1.521 | 1.254 | 1.442 | 1.639 | 2.013 | 1.601 |
| dropout_0.1 | 2.572 | 1.293 | — | 1.721 | 1.475 | 1.717 | 1.936 | 2.374 | 1.838 |
| adamw_lr2e-3 | 2.472 | 1.181 | — | 1.619 | 1.359 | 1.563 | 1.794 | 2.193 | 1.725 |
| adamw_lr5e-4 | 2.682 | 1.389 | — | 1.824 | 1.576 | 1.853 | 2.074 | 2.552 | 1.953 |
| muon | 1.828 | 1.104 | — | 1.512 | 1.220 | 1.324 | 1.554 | 1.898 | 1.525 |
| muon_lr0.04 | 1.772 | 1.101 | — | 1.507 | 1.211 | 1.308 | 1.535 | 1.866 | 1.501 |
| muon_lr0.01 | 2.084 | 1.158 | — | 1.569 | 1.293 | 1.443 | 1.674 | 2.047 | 1.632 |
| lion | 2.419 | 1.138 | — | 1.573 | 1.345 | 1.522 | 1.775 | 2.208 | 1.712 |
| qk_norm | 2.496 | 1.241 | — | 1.672 | 1.413 | 1.643 | 1.862 | 2.277 | 1.780 |
| qk_norm_lr3e-3 | 2.237 | 1.131 | — | 1.573 | 1.289 | 1.449 | 1.691 | 2.077 | 1.648 |
| relu2 | 2.434 | 1.216 | — | 1.640 | 1.385 | 1.599 | 1.820 | 2.216 | 1.735 |
| softcap15 | 2.543 | 1.272 | — | 1.699 | 1.446 | 1.689 | 1.904 | 2.328 | 1.812 |
| untie | 2.569 | 1.254 | — | 1.684 | 1.419 | 1.659 | 1.890 | 2.306 | 1.788 |
| wsd | 2.504 | 1.224 | — | 1.657 | 1.397 | 1.621 | 1.841 | 2.247 | 1.762 |
| nanochat_stack | 1.926 | 1.077 | — | 1.490 | 1.214 | 1.321 | 1.559 | 1.896 | 1.522 |
| nanochat_stack_muon | 1.641 | 0.982 | — | 1.376 | 1.090 | 1.152 | 1.397 | 1.695 | 1.380 |
| mtp1 | 2.523 | 1.253 | — | 1.688 | 1.434 | 1.652 | 1.877 | 2.300 | 1.792 |
| mtp1_w0.1 | 2.529 | 1.253 | — | 1.685 | 1.434 | 1.657 | 1.879 | 2.303 | 1.798 |
| mtp2 | 2.524 | 1.255 | — | 1.685 | 1.434 | 1.657 | 1.886 | 2.312 | 1.791 |
| qat8 | 2.544 | 1.260 | — | 1.692 | 1.436 | 1.671 | 1.891 | 2.310 | 1.800 |
| qat4 | 2.551 | 1.265 | — | 1.699 | 1.440 | 1.678 | 1.898 | 2.323 | 1.806 |
| qat4_late | 2.545 | 1.261 | — | 1.694 | 1.438 | 1.674 | 1.892 | 2.313 | 1.801 |
| qat3_late | 2.558 | 1.270 | — | 1.703 | 1.447 | 1.687 | 1.905 | 2.327 | 1.812 |
| qk_gain5 | 2.374 | 1.266 | 1.483 | 1.693 | 1.432 | 1.643 | 1.869 | 2.319 | 1.784 |
| leaky_relu2 | 2.462 | 1.233 | — | 1.663 | 1.394 | 1.615 | 1.835 | 2.248 | 1.749 |
| mlp3x | 2.524 | 1.264 | 1.479 | 1.693 | 1.433 | 1.663 | 1.882 | 2.308 | 1.797 |
| parallel_residual | 2.516 | 1.246 | — | 1.679 | 1.426 | 1.651 | 1.881 | 2.303 | 1.795 |
| recur_1-2x2 | 2.547 | 1.263 | 1.475 | 1.705 | 1.448 | 1.678 | 1.905 | 2.332 | 1.815 |
| ema | 2.561 | 1.276 | — | 1.706 | 1.452 | 1.699 | 1.914 | 2.340 | 1.820 |
| doc_aligned | 3.045 | 2.206 | 2.129 | 2.236 | 1.983 | 2.132 | 2.340 | 3.171 | 2.073 |
| limited_base | 2.743 | 1.537 | 1.760 | 1.804 | 1.494 | 1.854 | 1.983 | 2.410 | 1.896 |
| limited_dropout0.1 | 2.737 | 1.542 | 1.757 | 1.827 | 1.531 | 1.865 | 2.018 | 2.442 | 1.923 |
| limited_wd0.8 | 2.735 | 1.543 | — | 1.836 | 1.531 | 1.872 | 2.021 | 2.448 | 1.922 |
| limited_ema | 2.715 | 1.533 | — | 1.820 | 1.517 | 1.861 | 2.001 | 2.424 | 1.906 |
