# julia Julia/test_request_guard.jl
using Test

include("request_guard.jl")

@testset "names" begin
    @test is_valid_dataset("ah100040060sxs_p0px1010_cl.evt.gz")
    @test all(!is_valid_dataset, ["", "..", ".x", "../x", "a/b", "a\\b", "x' OR 1=1", "a\n", "x(y)", "x[1]"])
    @test is_valid_mission("hitomi") && is_valid_mission("")
    @test all(!is_valid_mission, ["../x", "db?host=evil", "a/b", "a\n"])
    @test is_valid_root_path("xwebql")
    @test all(!is_valid_root_path, ["", "..", "%2e%2e", "a'b"])
    @test html_escape("<a href='x'>&\"") == "&lt;a href=&#39;x&#39;&gt;&amp;&quot;"
end

@testset "documents" begin
    mktempdir() do dir
        root = mkdir(joinpath(dir, "htdocs"))
        mkdir(joinpath(root, "sub"))
        write(joinpath(root, "sub", "a b.js"), "")
        write(joinpath(dir, "config.ini"), "")
        symlink("sub", joinpath(root, "link"))
        symlink(joinpath(dir, "config.ini"), joinpath(root, "outside"))

        @test !isnothing(resolve_document(root, "/sub/a%20b.js?v=1"))
        @test !isnothing(resolve_document(root, "/link/a%20b.js"))

        for target in ["/", "/sub", "/none", "/../config.ini", "/%2e%2e/config.ini", "/..%2fconfig.ini",
            "/sub/%2E%2E/%2e%2e/config.ini", "/..%5cconfig.ini", "/outside", "/a%00", "/%ff", "/%", "/%zz"]
            @test isnothing(resolve_document(root, target))
        end
    end
end

@testset "hosts" begin
    extra = ["x.example.org"]

    for host in ["localhost:8080", "LOCALHOST", "127.0.0.1:8080", "192.168.1.5", "[::1]:8080", "x.example.org", gethostname()]
        @test is_host_allowed(host, extra)
    end

    for host in ["", "evil.example:8080", "localhost.evil.example", "127.0.0.1.evil.example", "[evil.example]"]
        @test !is_host_allowed(host, extra)
    end

    @test is_origin_allowed("http://localhost:8080", "localhost:8080", extra)
    @test is_origin_allowed("https://x.example.org", "localhost:8080", extra)
    @test !any(o -> is_origin_allowed(o, "localhost:8080", extra),
        ["null", "http://evil.example", "http://localhost:3000", "http://localhost:8080.evil.example"])
end

@testset "addresses" begin
    @test all(is_public_ip, [ip"8.8.8.8", ip"133.40.1.1", ip"172.32.0.1", ip"2001:4860:4860::8888", ip"::ffff:8.8.8.8"])
    @test !any(is_public_ip, [ip"127.0.0.1", ip"0.0.0.0", ip"10.1.2.3", ip"172.31.0.1", ip"192.168.1.1", ip"169.254.169.254",
        ip"224.0.0.1", ip"255.255.255.255", ip"::", ip"::1", ip"fe80::1", ip"fc00::1", ip"::ffff:127.0.0.1", ip"64:ff9b::7f00:1", ip"2002:7f00:1::"])

    @test is_http_url("https://data.darts.isas.jaxa.jp/x.evt.gz")
    @test !any(is_http_url, ["file:///etc/passwd", "ftp://x/y", "/etc/passwd", "http://", "httpx://a", "https://a b"])
end

@testset "image ranges" begin
    @test check_image_range(1, 10, -4, 5) == (10, 10)
    @test_throws ErrorException check_image_range(10, 1, 1, 10)
    @test_throws ErrorException check_image_range(1, 10^6, 1, 10^6)
    @test_throws ErrorException check_image_range(typemin(Int), typemax(Int), 1, 10)
    @test_throws MethodError check_image_range(1.5, 2, 1, 2)
end

# a local HTTP server must be out of reach, unless explicitly allowed
@testset "downloads" begin
    server = listen(ip"127.0.0.1", 0)
    port = getsockname(server)[2]
    requests = Ref(0)

    @async while isopen(server)
        socket = try
            accept(server)
        catch _
            break
        end
        @async begin
            line = readline(socket)
            line == "" || (requests[] += 1)
            write(socket, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi")
            close(socket)
        end
    end

    for host in ["127.0.0.1", "localhost"]
        @test_throws Exception safe_download("http://$host:$port/")
    end
    @test requests[] == 0
    @test_throws ErrorException safe_download("file:///etc/hosts")

    global ALLOW_PRIVATE_URLS = true
    @test read(safe_download("http://127.0.0.1:$port/"), String) == "hi"
    global ALLOW_PRIVATE_URLS = false
    close(server)
end
