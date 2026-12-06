//! `rebacd`, as this repository builds it: the projection, and no other index.

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    rebacd::cli::main(Vec::new()).await
}
