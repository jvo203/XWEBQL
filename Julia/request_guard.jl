# Validation of everything that arrives over the network. No dependency on the rest of the server,
# the tests are in test_request_guard.jl

using Downloads
using Sockets

# "url=" may point to private / loopback addresses (off by default, see is_public_ip)
ALLOW_PRIVATE_URLS = false

# extra host names under which the local version may be accessed
ALLOWED_HOSTS = String[]

# limits for the images requested via WebSockets
const MAX_COORDINATE = 2^30
const MAX_IMAGE_SIDE = 2^20
const MAX_IMAGE_PIXELS = 2^26 # 8192 x 8192

const HTML_ESCAPES =
    ('&' => "&amp;", '<' => "&lt;", '>' => "&gt;", '"' => "&quot;", '\'' => "&#39;")

html_escape(s::AbstractString) = replace(s, HTML_ESCAPES...)

# the first path segment ("xwebql"), it becomes a symbolic link in htdocs
is_valid_root_path(s::AbstractString) = occursin(r"\A[A-Za-z0-9_-]{1,64}\z", s)

# a mission is both a directory name and a PostgreSQL database name
is_valid_mission(s::AbstractString) = occursin(r"\A[A-Za-z0-9_]{0,63}\z", s)

# a file name without any directories
is_valid_dataset(s::AbstractString) = occursin(r"\A[A-Za-z0-9_+-][A-Za-z0-9_.+-]{0,254}\z", s)

"""
Maps an HTTP request target onto an existing file inside `root`, returns `nothing` if there is none.
"""
function resolve_document(root::AbstractString, target::AbstractString)
    path = try
        HTTP_unescape(first(split(target, '?')))
    catch _
        return nothing
    end

    if !isvalid(path) || occursin('\0', path) || occursin('\\', path)
        return nothing
    end

    segments = split(path, '/', keepempty=false)

    # compare the decoded segments: "%2e%2e" is the same as ".."
    if isempty(segments) || any(s -> startswith(s, "."), segments)
        return nothing
    end

    try
        base = realpath(root)
        file = realpath(joinpath(base, segments...))

        # do not follow symbolic links out of the root
        return startswith(file, joinpath(base, "")) && isfile(file) ? file : nothing
    catch _
        return nothing # does not exist
    end
end

function HTTP_unescape(s::AbstractString)
    occursin('%', s) || return String(s)

    bytes = codeunits(s)
    out = UInt8[]
    i = 1

    while i <= length(bytes)
        if bytes[i] == UInt8('%')
            i + 2 <= length(bytes) || throw(ArgumentError("a truncated % sequence"))
            push!(out, parse(UInt8, String(bytes[(i+1):(i+2)]), base=16))
            i += 3
        else
            push!(out, bytes[i])
            i += 1
        end
    end

    return String(out)
end

# ---- the local version: DNS rebinding and cross-site requests ----

# strip the port, IPv6 brackets are retained
function host_name(authority::AbstractString)
    m = match(r"\A(\[[^\]]*\]|[^:]*)(?::\d*)?\z", authority)
    return isnothing(m) ? "" : lowercase(rstrip(m[1], '.'))
end

function can_parse(::Type{T}, s::AbstractString) where {T<:IPAddr}
    try
        parse(T, s)
        return true
    catch _
        return false
    end
end

function is_ip_address(name::AbstractString)
    if startswith(name, "[") && endswith(name, "]")
        return can_parse(IPv6, chop(name, head=1, tail=1))
    end

    # only the dotted-decimal form
    return occursin(r"\A\d{1,3}(\.\d{1,3}){3}\z", name) && can_parse(IPv4, name)
end

function is_host_allowed(host::AbstractString, extra=ALLOWED_HOSTS)
    name = host_name(host)
    isempty(name) && return false

    if name == "localhost" || endswith(name, ".localhost") || is_ip_address(name)
        return true # DNS rebinding needs a domain name
    end

    own = lowercase(gethostname())
    short = String(first(split(own, '.')))

    return name in (own, short, short * ".local") || name in host_name.(extra)
end

function is_origin_allowed(origin::AbstractString, host::AbstractString, extra=ALLOWED_HOSTS)
    parts = split(origin, "://", limit=2)
    length(parts) == 2 || return false # i.e. "null"

    return lowercase(parts[2]) == lowercase(host) || host_name(parts[2]) in host_name.(extra)
end

# ---- external downloads ----

const PRIVATE_IPV4 = [
    (ip"0.0.0.0", 8),
    (ip"10.0.0.0", 8),
    (ip"100.64.0.0", 10),
    (ip"127.0.0.0", 8),
    (ip"169.254.0.0", 16),
    (ip"172.16.0.0", 12),
    (ip"192.0.0.0", 24),
    (ip"192.0.2.0", 24),
    (ip"192.168.0.0", 16),
    (ip"198.18.0.0", 15),
    (ip"198.51.100.0", 24),
    (ip"203.0.113.0", 24),
    (ip"224.0.0.0", 3), # multicast, reserved, broadcast
]

function is_public_ip(ip::IPv4)
    return !any(((net, bits),) -> (ip.host >> (32 - bits)) == (net.host >> (32 - bits)), PRIVATE_IPV4)
end

function is_public_ip(ip::IPv6)
    h = ip.host

    # addresses with an embedded IPv4: mapped, NAT64 and 6to4
    if (h >> 32) == 0xffff || (h >> 32) == (UInt128(0x0064ff9b) << 64)
        return is_public_ip(IPv4(UInt32(h & 0xffffffff)))
    end

    if (h >> 112) == 0x2002
        return is_public_ip(IPv4(UInt32((h >> 80) & 0xffffffff)))
    end

    # global unicast 2000::/3 without Teredo 2001::/32 and documentation 2001:db8::/32
    return (h >> 125) == 1 && (h >> 96) != 0x20010000 && (h >> 96) != 0x20010db8
end

is_http_url(url::AbstractString) = occursin(r"\Ahttps?://[^\s/?#]"i, url) && !occursin(r"[\s\0]", url)

# these are missing from LibCURL.jl
const CURLOPT_PREREQFUNCTION = 20312
const CURLOPT_PROTOCOLS_STR = 10318
const CURLOPT_REDIR_PROTOCOLS_STR = 10319

# libcurl calls it after connecting, right before sending each request. Checking the actual address
# (as opposed to resolving the name beforehand) also covers redirects and changing DNS answers.
function curl_prereq(::Ptr{Cvoid}, ip::Cstring, ::Cstring, ::Cint, ::Cint)::Cint
    try
        address = parse(IPAddr, first(split(unsafe_string(ip), '%')))
        return is_public_ip(address) ? 0 : 1 # 1 - abort
    catch _
        return 1
    end
end

"""
Downloads an http(s) URL to a temporary file, refusing non-public addresses unless ALLOW_PRIVATE_URLS is set.
"""
function safe_download(url::AbstractString; progress=nothing)
    is_http_url(url) || error("only http:// and https:// URLs are supported")

    downloader = Downloads.Downloader()
    downloader.easy_hook =
        (easy, info) -> begin
            Downloads.Curl.setopt(easy, CURLOPT_PROTOCOLS_STR, "http,https")
            Downloads.Curl.setopt(easy, CURLOPT_REDIR_PROTOCOLS_STR, "http,https")

            if !ALLOW_PRIVATE_URLS
                callback = @cfunction(curl_prereq, Cint, (Ptr{Cvoid}, Cstring, Cstring, Cint, Cint))
                Downloads.Curl.setopt(easy, CURLOPT_PREREQFUNCTION, callback)
            end
        end

    output = tempname()

    try
        return Downloads.download(url, output; downloader=downloader, progress=progress)
    catch _
        rm(output, force=true) # a partial download
        rethrow()
    end
end

# ---- WebSocket requests ----

"""Checks an inclusive range of image pixels, returns its dimensions."""
function check_image_range(x1::Integer, x2::Integer, y1::Integer, y2::Integer)
    if any(v -> !(-MAX_COORDINATE <= v <= MAX_COORDINATE), (x1, x2, y1, y2))
        error("image coordinates out of range")
    end

    width = x2 - x1 + 1
    height = y2 - y1 + 1

    if !(1 <= width <= MAX_IMAGE_SIDE && 1 <= height <= MAX_IMAGE_SIDE) ||
       width * height > MAX_IMAGE_PIXELS
        error("invalid image dimensions: $width x $height")
    end

    return width, height
end
