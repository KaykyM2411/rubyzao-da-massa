use std::sync::atomic::{AtomicUsize, Ordering};
use std::os::unix::io::AsRawFd;
use tokio::io::copy_bidirectional;
use tokio::net::{TcpListener, TcpStream};
use libc::TCP_NODELAY;

static COUNTER: AtomicUsize = AtomicUsize::new(0);

fn set_nodelay(fd: i32) {
    let one: libc::c_int = 1;
    unsafe {
        libc::setsockopt(
            fd,
            libc::IPPROTO_TCP,
            TCP_NODELAY,
            &one as *const _ as *const libc::c_void,
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
    }
}

fn env_or(key: &str, default: &str) -> String {
    std::env::var(key).unwrap_or_else(|_| default.to_string())
}

#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let bind = env_or("PROXY_BIND", "0.0.0.0:9999");
    let backend1 = env_or("BACKEND_1", "127.0.0.1:3000");
    let backend2 = env_or("BACKEND_2", "127.0.0.1:3001");
    let backends = vec![backend1, backend2];

    let listener = TcpListener::bind(&bind).await?;

    loop {
        let (mut client, _) = listener.accept().await?;
        set_nodelay(client.as_raw_fd());
        let idx = COUNTER.fetch_add(1, Ordering::Relaxed) % backends.len();
        let target = backends[idx].clone();

        tokio::spawn(async move {
            match TcpStream::connect(&target).await {
                Ok(mut backend) => {
                    set_nodelay(backend.as_raw_fd());
                    let _ = copy_bidirectional(&mut client, &mut backend).await;
                }
                Err(e) => {
                    eprintln!("proxy connect err {}: {}", target, e);
                }
            }
        });
    }
}
