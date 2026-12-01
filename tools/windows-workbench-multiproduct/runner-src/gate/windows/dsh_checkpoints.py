"""Registered DSH checkpoints for the single-task and desktop preflight entry points."""

DEFAULT_DSH_BASELINE = "v3"

DSH_CHECKPOINTS = {
    "v2": ("@@CFG:dsh.checkpoint_1_name@@", "@@CFG:dsh.checkpoint_1_id@@"),
    "v3": ("@@CFG:dsh.checkpoint_2_name@@", "@@CFG:dsh.checkpoint_2_id@@"),
}
