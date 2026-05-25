use std::sync::atomic::{AtomicUsize, Ordering};
use tokio::io::copy_bidirectional;
use tokio::net::{TcpListener, TcpStream};

static COUNTER: AtomicUsize = AtomicUsize::new(0);

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let listener = TcpListener::bind("0.0.0.0:9999").await?;
    let backends = vec!["api1:3000", "api2:3000"];

    loop {
        let (mut client, _) = listener.accept().await?;
        let idx = COUNTER.fetch_add(1, Ordering::Relaxed) % backends.len();
        let target = backends[idx];

        tokio::spawn(async move {
            match TcpStream::connect(target).await {
                Ok(mut backend) => {
                    let _ = copy_bidirectional(&mut client, &mut backend).await;
                }
                Err(e) => {
                    eprintln!("proxy connect err {}: {}", target, e);
                }
            }
        });
    }
}
