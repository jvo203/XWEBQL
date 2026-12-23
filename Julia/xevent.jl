using Dates
using Distributed
using Downloads
using FITSIO
using FHist
using ImageTransformations, Interpolations
using JSON
using Printf
using Serialization
using ThreadsX
using UUIDs

# using a local custom (faster) version of BayesHistogram.jl
#include("BayesHistogram.jl")
#using .BayesHistogram

include("FORTRAN.jl")
include("request_guard.jl")

struct FastBayesHistogram
    edges::Ptr{Float32}
    centers::Ptr{Float32}
    widths::Ptr{Float32}
    heights::Ptr{Float32}
    n::Cint
end

FastBayesHistogram(hist::Ptr{FastBayesHistogram}) = unsafe_load(hist)

function FastBayesianBinning(x::Vector{Float32}, n::Integer, resolution::Integer=512)
    return ccall(
        fast_bayesian_binning_fptr,
        Ptr{FastBayesHistogram},
        (Ref{Float32}, Ref{Clonglong}, Ref{Cint}),
        x,
        Int64(n),
        Int32(resolution),
    )
end

function ParallelBayesianBinning(x::Vector{Float32}, n::Integer, resolution::Integer=512)
    return ccall(
        parallel_bayesian_binning_fptr,
        Ptr{FastBayesHistogram},
        (Ref{Float32}, Ref{Clonglong}, Ref{Cint}),
        x,
        Int64(n),
        Int32(resolution),
    )
end

function FastBayesianBinningEnergyRange(
    x::Vector{Float32},
    n::Integer,
    emin::Float32,
    emax::Float32,
    resolution::Integer=512,
)
    return ccall(
        fast_bayesian_binning_energy_range_fptr,
        Ptr{FastBayesHistogram},
        (Ref{Float32}, Ref{Clonglong}, Ref{Cfloat}, Ref{Cfloat}, Ref{Cint}),
        x,
        Int64(n),
        emin,
        emax,
        Int32(resolution),
    )
end

function DeleteBlocks(ptr::Ptr{FastBayesHistogram})
    return ccall(delete_blocks_fptr, Nothing, (Ref{FastBayesHistogram},), ptr)
end

const HITOMI_SXS_PI2eV = 0.5f0
const HITOMI_SXI_PI2eV = 6.0f0
const XRISM_RESOLVE_PI2eV = 0.5f0
const XRISM_XTEND_PI2eV = 6.0f0

@enum Quality low medium high
@enum Beam CIRCLE SQUARE # "square" is a reserved Julia function

# never eval() any strings received from the clients
function parse_quality(s)::Quality
    s == "low" && return low
    s == "high" && return high
    return medium
end

function parse_beam(s)::Beam
    name = lowercase(string(s))
    name == "circle" && return CIRCLE
    name == "square" && return SQUARE
    error("an unknown beam shape")
end

cache_filename(uri::String) = XCACHE * "/" * string(uuid5(UUIDs.namespace_url, uri)) * ".jls"

strip_file_scheme(uri::String) = String(chopprefix(uri, "file://"))

function serialize_dataset(x)
    global XCACHE
    local filename

    println("Finalizing $(x.id) :: $(x.uri)...")

    if (has_events(x) && !has_error(x))
        println("Serializing $(x.id) :: $(x.uri)...")

        try
            filename = cache_filename(x.uri)
        catch e
            println("Failed to create a UUID from $(x.uri): $e")
            return
        end

        # only serialise if the cache file does not exist
        if !isfile(filename)
            # an interrupted write must not leave a truncated cache file behind
            tmp = filename * "." * string(uuid4()) * ".tmp"

            try
                serialize(tmp, x)
                mv(tmp, filename, force=true)
                println("Serialized $(x.id) :: $(x.uri) to $filename")
            catch e
                println("Failed to serialize a dataset: $e")
                rm(tmp, force=true)
            end
        end
    end

    println("Finalized $(x.id) :: $(x.uri).")
end

finale(x) = @async serialize_dataset(x)

# energy cap
#const MAXIMUM_ENERGY = Float32(30000.0) # eV
const MAXIMUM_ENERGY = Float32(20000.0) # eV

mutable struct XDataSet
    id::String
    uri::String
    # metadata
    num_events::Integer

    # header    
    header::Any

    # data
    x::Any
    y::Any
    energy::Any

    # house-keeping
    has_events::Threads.Atomic{Bool}
    has_error::Threads.Atomic{Bool}
    created::Threads.Atomic{Float64}
    last_accessed::Threads.Atomic{Float64}
    progress::Threads.Atomic{Int}
    total::Threads.Atomic{Int}
    elapsed::Threads.Atomic{Float64}

    function XDataSet()
        new(
            "",
            "",
            0,
            nothing,
            nothing,
            nothing,
            nothing,
            Threads.Atomic{Bool}(false),
            Threads.Atomic{Bool}(false),
            Threads.Atomic{Float64}(datetime2unix(now())),
            Threads.Atomic{Float64}(0.0),
            Threads.Atomic{Int}(0),
            Threads.Atomic{Int}(0),
            Threads.Atomic{Float64}(0.0),
        )
    end

    function XDataSet(id::String, uri::String)
        new(
            id,
            uri,
            0,
            nothing,
            nothing,
            nothing,
            nothing,
            Threads.Atomic{Bool}(false),
            Threads.Atomic{Bool}(false),
            Threads.Atomic{Float64}(datetime2unix(now())),
            Threads.Atomic{Float64}(datetime2unix(now())),
            Threads.Atomic{Int}(0),
            Threads.Atomic{Int}(0),
            Threads.Atomic{Float64}(0.0),
        )
    end
end

function update_timestamp(xobject::XDataSet)
    xobject.last_accessed[] = datetime2unix(now())
end

function has_events(xobject::XDataSet)::Bool
    return xobject.has_events[]
end

function has_error(xobject::XDataSet)::Bool
    return xobject.has_error[]
end

function get_elapsed(xobject::XDataSet)::Float64
    return datetime2unix(now()) - xobject.last_accessed[]
end

function dataset_exists(datasetid::String, xobjects, xlock)::Bool
    key_exists = false

    lock(xlock)

    try
        key_exists = haskey(xobjects, datasetid)
    finally
        unlock(xlock)
    end

    return key_exists
end

function insert_dataset(dataset::XDataSet, xobjects, xlock)
    lock(xlock)

    try
        datasetid = dataset.id
        xobjects[datasetid] = dataset
    catch e
        println("Failed to insert a dataset: $e")
    finally
        unlock(xlock)
    end
end

"""
Inserts a dataset unless a concurrent request has already done so (failed datasets are replaced).
Returns the dataset in use and whether it is the new one.
"""
function get_or_insert_dataset(dataset::XDataSet, xobjects, xlock)
    lock(xlock) do
        existing = get(xobjects, dataset.id, nothing)

        if !isnothing(existing) && !has_error(existing)
            return existing, false
        end

        xobjects[dataset.id] = dataset
        return dataset, true
    end
end

# returns an empty dataset (id == "") if it is not in memory
function get_dataset(datasetid::String, xobjects, xlock)::XDataSet
    lock(xlock) do
        return get(XDataSet, xobjects, datasetid)
    end
end

function get_progress(xobject::XDataSet)
    progress = 0.0

    if xobject.total[] > 0
        progress = 100.0 * Float64(xobject.progress[]) / Float64(xobject.total[])
    end

    return progress, xobject.elapsed[]
end

function garbage_collector(xobjects, xlock, timeout::Int64)
    global running

    try
        while running
            sleep(10)

            # a non-positive timeout: keep the datasets forever
            timeout > 0 || continue

            # the requests modify the dictionary at the same time, do not iterate over it without a lock
            expired = lock(xlock) do
                ids = [id for (id, xobject) in xobjects if get_elapsed(xobject) > timeout]
                [pop!(xobjects, id) for id in ids]
            end

            for xobject in expired
                println("Purging a dataset '$(xobject.id)' ...")
                finalize(xobject)
            end

            if !isempty(expired)
                expired = nothing

                # do not wait, trigger garbage collection *NOW*
                GC.gc()

                # yet another run to trigger finalizers ...
                GC.gc()
            end
        end
    catch e
        global running = false
        if e isa InterruptException
            @info "Garbage collection loop interrupted."
        else
            @warn(e)
        end
    end

    @info "Garbage collection loop terminated."
end

function load_events(xdataset::XDataSet)
    global XCACHE
    local f, uri

    uri = xdataset.uri
    download = ""

    println("loading $uri::$(xdataset.id)")

    if is_http_url(uri)
        try
            function download_progress(total::Integer, progress::Integer)
                println("$(xdataset.id) :: downloaded: $progress / $total")

                try
                    xdataset.total[] = total
                    xdataset.progress[] = progress
                    xdataset.elapsed[] = datetime2unix(now()) - xdataset.created[]
                catch e
                    println("Failed to update progress: $e")
                end
            end

            download = safe_download(uri, progress=download_progress)
        catch e
            println("Failed to download events: $e")
            xdataset.has_error[] = true
            return
        end
    end

    try
        # the extended CFITSIO syntax "file(copy)[filter]" can write files, do not interpret the names
        f = FITS(download != "" ? download : strip_file_scheme(uri), extendedparser=false)
    catch e
        println("Failed to open events: $e")
        xdataset.has_error[] = true
        rm(download, force=true)
        return
    end

    xdataset.total[] = 1
    xdataset.progress[] = 1

    try
        xdataset.header = read_header(f[2])
        println("#keywords: ", length(xdataset.header))

        PI2eV = getEnergyConversionFactor(xdataset.header)

        @time begin
            x = read(f[2], "X")
            y = read(f[2], "Y")
            energy = read(f[2], "PI") .* PI2eV
        end

        # create a mask to filter out invalid energy values (<= 0.0)
        mask = energy .> 0.0
        x = x[mask]
        y = y[mask]
        energy = energy[mask]

        nevents = length(x)
        println("nevents = ", nevents)

        xdataset.num_events = nevents
        xdataset.x = x
        xdataset.y = y
        xdataset.energy = log.(energy)
        xdataset.has_events[] = true
    catch e
        println("Failed to load events: $e")
        xdataset.has_error[] = true
    finally
        update_timestamp(xdataset)
        close(f)
        rm(download, force=true)
    end
end

function getImageSpectrum(xobject::XDataSet, width::Integer, height::Integer)
    local scale::Float32, pixels, mask
    local image_width::Integer, image_height::Integer
    local inner_width::Integer, inner_height::Integer
    local min_count, max_count

    bDownsize = false

    println("getImage::$(xobject.id)/($width)/($height)")

    # first prepare (pixels,mask) then downsize as and when necessary
    (pixels, mask, xmin, xmax, ymin, ymax) = getImage(xobject)

    # get the maximum count    
    min_count = 1
    max_count = ThreadsX.maximum(pixels)

    println("size(pixels) = ", size(pixels))
    println("size(mask) = ", size(mask))
    println("x: ($xmin, $xmax); y: ($ymin, $ymax)")
    println("min_count = $min_count, max_count = ", max_count)

    # the spectrum    
    (spectrum, E_min, E_max, num_channels) =
        getBayesSpectrum(xobject, getNumChannels(xobject.header))
    println("E_min = ", E_min)
    println("E_max = ", E_max)
    println("energy spectrum #bins: ", num_channels)

    # JSON + HEADER
    (header, json) =
        getHeader(xobject, pixels, xmin, xmax, ymin, ymax, E_min, E_max, num_channels)
    println(header)
    println(json)

    # finally downsize the image (optional)
    inner_width = size(pixels, 1)
    inner_height = size(pixels, 2)

    try
        scale = get_image_scale(width, height, inner_width, inner_height)
    catch e
        println(e)
        scale = 1.0
    end

    if scale < 1.0
        image_width = max(1, floor(Integer, scale * inner_width))
        image_height = max(1, floor(Integer, scale * inner_height))
        bDownsize = true
    else
        image_width = inner_width
        image_height = inner_height
    end

    println("scale = $scale, image: $image_width x $image_height, bDownsize: $bDownsize")

    # downsize the pixels & mask    
    if bDownsize
        try
            task = Threads.@spawn pixels = imresize(pixels, (image_width, image_height))
            mask = Bool.(imresize(mask, (image_width, image_height), method=Constant())) # use Nearest-Neighbours for the mask
            wait(task)
        catch e
            println(e)
        end
    end

    # apply a logarithm to pixels
    pixels = Float32.(log.(pixels))

    # replace Infinity by 0.0
    pixels[isinf.(pixels)] .= Float32(0.0)

    # return the image and a Bayesian Blocks spectrum
    return (pixels, mask, spectrum, header, json, min_count, max_count)
end

function getImage(xobject::XDataSet)
    local h_weighted, h_count, h_mean

    x = xobject.x
    y = xobject.y
    energy = xobject.energy

    xmin = minimum(x)
    xmax = maximum(x)
    ymin = minimum(y)
    ymax = maximum(y)

    edges = ((xmin-0.5):1:(xmax+0.5), (ymin-0.5):1:(ymax+0.5))

    # make a mask (energy is a natural logarithm of eV)
    mask = [energy[i] <= log(MAXIMUM_ENERGY) for i = 1:length(x)]

    # filter the x, y, energy arrays using the mask
    x = x[mask]
    y = y[mask]

    #=
    energy = energy[mask]

    # 1. Total energy per pixel (Weighted)
    task = Threads.@spawn h_weighted = Hist2D(
        (x, y);
        weights=energy,
        binedges=edges,
    )
    =#

    # 2. Count per pixel (Unweighted)
    @time h_count = Hist2D(
        (x, y);
        binedges=edges,
    )
    pixels = bincounts(h_count)

    #wait(task)

    # 3. Element-wise division yields the mean energy per bin
    # (Use FHist's underlying counts matrix, handling 0/0 if necessary)
    #h_mean = bincounts(h_weighted) ./ pixels

    # set the mean energy to 0.0 where the count is 0
    #h_mean[pixels .== 0] .= 0.0

    # make a mask for the pixels
    mask = pixels .> 0

    return (pixels, mask, xmin, xmax, ymin, ymax)
end

function get_energy_range(xobject::XDataSet)
    energy = xobject.energy

    (E_min, E_max) = ThreadsX.extrema(energy) # log eV
    E_max = min(E_max, log(MAXIMUM_ENERGY)) # log eV

    return (exp(E_min) / 1000.0, exp(E_max) / 1000.0) # keV
end

function getBayesSpectrum(xobject::XDataSet, dx::Integer)
    energy = xobject.energy

    E_max = ThreadsX.maximum(energy) # log eV    
    E_max = min(E_max, log(MAXIMUM_ENERGY)) # log eV

    #=
    @time bl = bayesian_blocks(energy[(energy.<=E_max)], resolution=5 * dx)
    # get the bin centers, widths  and heights
    centers = Float32.(bl.centers)
    widths = Float32.(bl.widths)
    heights = Float32.(bl.heights)
    =#

    # cap the energy at E_max    
    energy = energy[(energy .<= E_max)]

    @time blocks = ParallelBayesianBinning(energy, length(energy), 5 * dx)
    hist = FastBayesHistogram(blocks)
    len = hist.n

    if len == 0
        DeleteBlocks(blocks)
        println("No events in the energy range.")
        throw("No events in the energy range.")
    end

    edges = unsafe_wrap(Array, hist.edges, len + 1)
    centers = unsafe_wrap(Array, hist.centers, len)
    widths = unsafe_wrap(Array, hist.widths, len)
    heights = unsafe_wrap(Array, hist.heights, len)

    # get the E_min and E_max from the bin edges        
    E_min = Float32(edges[1]) # log eV
    E_max = Float32(edges[end]) # log eV

    # spectrum = JSON object, zip through centers, heights and widths
    spectrum = JSON.json([
        Dict("center" => c, "height" => h, "width" => w) for
        (c, h, w) in zip(centers, heights, widths)
    ])

    DeleteBlocks(blocks)

    return (spectrum, E_min, E_max, len)
end

function getViewport(
    x,
    y,
    energy,
    xmin::Integer,
    xmax::Integer,
    ymin::Integer,
    ymax::Integer,
    emin::Float32,
    emax::Float32,
)
    # make a mask
    mask = [
        (xmin <= x <= xmax && ymin <= y <= ymax && emin <= e <= emax) for
        (x, y, e) in zip(x, y, energy)
    ]

    edges = ((xmin-0.5):1:(xmax+0.5), (ymin-0.5):1:(ymax+0.5))

    h_count = Hist2D(
        (x[mask], y[mask]);
        binedges=edges,
        overflow=false,
    )
    pixels = bincounts(h_count)

    # make a mask for the pixels
    mask = pixels .> 0

    # get the maximum count    
    min_count = 1
    max_count = ThreadsX.maximum(pixels)

    # apply a logarithm to pixels
    pixels = Float32.(log.(pixels))

    # replace Infinity by 0.0
    pixels[isinf.(pixels)] .= Float32(0.0)

    return (pixels, mask, min_count, max_count)
end

function getSquareSpectrum(
    x,
    y,
    energy,
    E_min::Float32,
    E_max::Float32,
    x1::Integer,
    x2::Integer,
    y1::Integer,
    y2::Integer,
    dx::Integer,
)
    ΔE = (E_max - E_min) / dx

    println("E_min = ", E_min)
    println("E_max = ", E_max)
    println("ΔE = ", ΔE)

    # find points within a square    
    mask = [(x1 <= x <= x2 && y1 <= y <= y2) for (x, y) in zip(x, y)]
    packed = energy[mask]
    @time blocks =
        FastBayesianBinningEnergyRange(packed, length(packed), E_min, E_max, 5 * dx)

    hist = FastBayesHistogram(blocks)
    len = hist.n

    if len == 0
        DeleteBlocks(blocks)
        println("No events in the space-energy range.")
        throw("No events in the space-energy range.")
    end

    centers = unsafe_wrap(Array, hist.centers, len)
    widths = unsafe_wrap(Array, hist.widths, len)
    heights = unsafe_wrap(Array, hist.heights, len)

    # spectrum = JSON object, zip through centers, heights and widths
    spectrum = JSON.json([
        Dict("center" => c, "height" => h, "width" => w) for
        (c, h, w) in zip(centers, heights, widths)
    ])
    println("getSquareSpectrum::#bins: ", hist.n)

    DeleteBlocks(blocks)

    return spectrum
end

function getCircleSpectrum(
    x,
    y,
    energy,
    E_min::Float32,
    E_max::Float32,
    cx::Integer,
    cy::Integer,
    r2::Integer,
    dx::Integer,
)
    ΔE = (E_max - E_min) / dx

    println("E_min = ", E_min)
    println("E_max = ", E_max)
    println("ΔE = ", ΔE)

    # find points within a circle    
    mask = [(x - cx)^2 + (y - cy)^2 <= r2 for (x, y) in zip(x, y)]
    #@time mask2 = ThreadsX.map((xi, yi) -> (xi - cx)^2 + (yi - cy)^2 <= r2, x, y)
    #println("mask == mask2: ", all(mask .== mask2))
    packed = energy[mask]
    blocks = FastBayesianBinningEnergyRange(packed, length(packed), E_min, E_max, 5 * dx)

    hist = FastBayesHistogram(blocks)
    len = hist.n

    if len == 0
        DeleteBlocks(blocks)
        println("No events in the space-energy range.")
        throw("No events in the space-energy range.")
    end

    centers = unsafe_wrap(Array, hist.centers, len)
    widths = unsafe_wrap(Array, hist.widths, len)
    heights = unsafe_wrap(Array, hist.heights, len)

    # spectrum = JSON object, zip through centers, heights and widths
    spectrum = JSON.json([
        Dict("center" => c, "height" => h, "width" => w) for
        (c, h, w) in zip(centers, heights, widths)
    ])
    println("getCircleSpectrum::#bins: ", hist.n)

    DeleteBlocks(blocks)

    return spectrum
end

function getKeyValueByComment(hdr::FITSHeader, comment::String)
    for i = 1:length(hdr)
        # match the comment exactly, trim the comment string
        if strip(hdr.comments[i]) == comment
            #println("hdr.keys[$i] = |", hdr.keys[i], "|, hdr.values[$i] = |", hdr.values[i], "|", ", hdr.comments[$i] = |", hdr.comments[i], "|")
            return hdr.values[i]
        end
    end

    # throw an exception
    println("getKeyValueByComment: '$comment' not found in ", hdr.comments)
    throw("getKeyValueByComment: comment not found: $comment")
end

function getEnergyConversionFactor(header::FITSHeader)::Float32
    # deliberately pass any exceptions higher up
    TELESCOP = uppercase(header["TELESCOP"])
    INSTRUME = uppercase(header["INSTRUME"])

    # HITOMI
    if TELESCOP == "HITOMI"
        if INSTRUME == "SXS"
            return HITOMI_SXS_PI2eV
        end

        if INSTRUME == "SXI"
            return HITOMI_SXI_PI2eV
        end
    end

    # XRISM
    if TELESCOP == "XRISM"
        if INSTRUME == "RESOLVE"
            return XRISM_RESOLVE_PI2eV
        end

        if INSTRUME == "XTEND"
            return XRISM_XTEND_PI2eV
        end
    end

    # throw an exception    
    throw(
        "getEnergyConversionFactor: unsupported 'TELESCOP'($TELESCOP) or 'INSTRUME'($INSTRUME)",
    )
end

function getNumChannels(header::FITSHeader)
    try
        TELESCOP = uppercase(header["TELESCOP"])
        INSTRUME = uppercase(header["INSTRUME"])

        # HITOMI
        if TELESCOP == "HITOMI"
            if INSTRUME == "SXS"
                return 128
            end

            if INSTRUME == "SXI"
                return 32
            end
        end

        # XRISM
        if TELESCOP == "XRISM"
            if INSTRUME == "RESOLVE"
                return 512
            end

            if INSTRUME == "XTEND"
                return 128
            end
        end
    catch _
        println("getNumChannels: 'TELESCOP' or 'INSTRUME' not found")
    end

    # a default number of channels
    return 128
end

function getHeader(
    xobject::XDataSet,
    pixels::AbstractArray,
    x1::Integer,
    x2::Integer,
    y1::Integer,
    y2::Integer,
    E1::Float32,
    E2::Float32,
    NAXIS3::Integer,
)
    global SERVER_STRING

    local CRVAL1, CDELT1, CRPIX1, CUNIT1, CTYPE1
    local CRVAL2, CDELT2, CRPIX2, CUNIT2, CTYPE2
    local CRVAL3, CDELT3, CRPIX3, CUNIT3, CTYPE3
    local BUNIT, BTYPE
    local OBJECT, RA_OBJ, DEC_OBJ, DATEOBS, TIMESYS
    local TELESCOP, INSTRUME, OBSERVER, EQUINOX, RADECSYS

    #println(xobject.header)

    # TELESCOP
    try
        TELESCOP = xobject.header["TELESCOP"]
    catch _
        TELESCOP = "UNKNOWN"
    end

    # INSTRUME
    try
        INSTRUME = xobject.header["INSTRUME"]
    catch _
        INSTRUME = "UNKNOWN"
    end

    # OBSERVER
    try
        OBSERVER = xobject.header["OBSERVER"]
    catch _
        OBSERVER = "UNKNOWN"
    end

    # EQUINOX
    try
        EQUINOX = xobject.header["EQUINOX"]
    catch _
        EQUINOX = "UNKNOWN"
    end

    # RADECSYS
    try
        RADECSYS = xobject.header["RADECSYS"]
    catch _
        RADECSYS = "UNKNOWN"
    end

    BUNIT = "counts"
    BTYPE = "COUNT DENSITY"

    println(
        "TELESCOP = $TELESCOP, INSTRUME = $INSTRUME, OBSERVER = $OBSERVER, EQUINOX = $EQUINOX, RADECSYS = $RADECSYS",
    )

    try
        CRPIX1 = getKeyValueByComment(xobject.header, "X image ref. pixel")
    catch _
        CRPIX1 = NaN
    end

    try
        CUNIT1 = getKeyValueByComment(xobject.header, "X units")
    catch _
        CUNIT1 = ""
    end

    try
        CRVAL1 = getKeyValueByComment(xobject.header, "X image ref. pixel coord. ($CUNIT1)")
    catch _
        CRVAL1 = NaN
    end

    try
        CDELT1 = getKeyValueByComment(xobject.header, "X image scale ($CUNIT1/pixel)")
    catch _
        CDELT1 = NaN
    end

    try
        CTYPE1 = getKeyValueByComment(xobject.header, "X coordinate type")
    catch _
        CTYPE1 = ""
    end

    println(
        "CRVAL1 = $CRVAL1, CDELT1 = $CDELT1, CRPIX1 = $CRPIX1, CUNIT1 = $CUNIT1, CTYPE1 = $CTYPE1",
    )

    try
        CRPIX2 = getKeyValueByComment(xobject.header, "Y image ref. pixel")
    catch _
        CRPIX2 = NaN
    end

    try
        CUNIT2 = getKeyValueByComment(xobject.header, "Y units")
    catch _
        CUNIT2 = ""
    end

    try
        CRVAL2 = getKeyValueByComment(xobject.header, "Y image ref. pixel coord. ($CUNIT2)")
    catch _
        CRVAL2 = NaN
    end

    try
        CDELT2 = getKeyValueByComment(xobject.header, "Y image scale ($CUNIT2/pixel)")
    catch _
        CDELT2 = NaN
    end

    try
        CTYPE2 = getKeyValueByComment(xobject.header, "Y coordinate type")
    catch _
        CTYPE2 = ""
    end

    println(
        "CRVAL2 = $CRVAL2, CDELT2 = $CDELT2, CRPIX2 = $CRPIX2, CUNIT2 = $CUNIT2, CTYPE2 = $CTYPE2",
    )

    # adjust the CRPIX1 and CRPIX2
    # CRPIX1 = CRPIX1 - x1 + 1
    # CRPIX2 = CRPIX2 - y1 + 1

    # re-base the axes 1 and 2
    OFFSETX = x1 - 1
    OFFSETY = y1 - 1

    # get the ra at x1    
    ra = CRVAL1 + (x1 - CRPIX1) * CDELT1

    # get the dec at y1
    dec = CRVAL2 + (y1 - CRPIX2) * CDELT2

    println("ra = $ra, dec = $dec")

    # re-base CRPIX1 and CRPIX2
    CRPIX1 = (x2 - x1 + 1) / 2
    CRPIX2 = (y2 - y1 + 1) / 2

    # re-base CRVAL1 and CRVAL2
    CRVAL1 = ra - (1 - CRPIX1) * CDELT1
    CRVAL2 = dec - (1 - CRPIX2) * CDELT2

    # manually create the third axis
    CRPIX3 = Float32(1.0) # first fix CRPIX3
    CDELT3 = (E2 - E1) / (NAXIS3 - 1)
    CRVAL3 = E1
    CUNIT3 = "eV"
    CTYPE3 = "LOG(ENERGY)"

    # if CDELT3 is Inf, replace it by an "Inf" string
    if isinf(CDELT3)
        CDELT3 = "Inf"
    end

    println(
        "CRVAL1 = $CRVAL1, CDELT1 = $CDELT1, CRPIX1 = $CRPIX1, CUNIT1 = $CUNIT1, CTYPE1 = $CTYPE1",
    )
    println(
        "CRVAL2 = $CRVAL2, CDELT2 = $CDELT2, CRPIX2 = $CRPIX2, CUNIT2 = $CUNIT2, CTYPE2 = $CTYPE2",
    )
    println(
        "CRVAL3 = $CRVAL3, CDELT3 = $CDELT3, CRPIX3 = $CRPIX3, CUNIT3 = $CUNIT3, CTYPE3 = $CTYPE3",
    )

    # RA_OBJ
    try
        RA_OBJ = xobject.header["RA_OBJ"]
    catch _
        RA_OBJ = CRVAL1
    end

    # DEC_OBJ
    try
        DEC_OBJ = xobject.header["DEC_OBJ"]
    catch _
        DEC_OBJ = CRVAL2
    end

    # OBJECT
    try
        OBJECT = xobject.header["OBJECT"]
    catch _
        OBJECT = "UNKNOWN"
    end

    # DATE-OBS
    try
        DATEOBS = xobject.header["DATE-OBS"]
    catch _
        DATEOBS = "UNKNOWN"
    end

    # TIMESYS
    try
        TIMESYS = xobject.header["TIMESYS"]
    catch _
        TIMESYS = "UNKNOWN"
    end

    println(
        "OBJECT = $OBJECT, RA_OBJ = $RA_OBJ, DEC_OBJ = $DEC_OBJ, DATEOBS = $DATEOBS, TIMESYS = $TIMESYS",
    )

    # make a new header from pixels
    new_header = default_header(pixels)
    #FITSIO.fitswrite("test.fits", pixels)

    # remove the "EXTEND" keyword
    delete!(new_header, "EXTEND")

    # manually override the number of axes
    new_header["NAXIS"] = 3
    # default_header() lists the dimensions in the reverse order
    new_header["NAXIS1"] = size(pixels, 1)
    new_header["NAXIS2"] = size(pixels, 2)
    new_header["NAXIS3"] = NAXIS3

    set_comment!(new_header, "NAXIS1", "width")
    set_comment!(new_header, "NAXIS2", "height")
    set_comment!(new_header, "NAXIS3", "Bayesian Blocks variable-width energy bins")

    # information about the target
    new_header["OBJECT"] = OBJECT
    new_header["TELESCOP"] = TELESCOP
    new_header["INSTRUME"] = INSTRUME
    new_header["OBSERVER"] = OBSERVER
    new_header["EQUINOX"] = EQUINOX
    new_header["RADECSYS"] = RADECSYS
    new_header["RA_OBJ"] = RA_OBJ
    new_header["DEC_OBJ"] = DEC_OBJ
    new_header["DATE-OBS"] = DATEOBS
    new_header["TIMESYS"] = TIMESYS

    # WCS
    new_header["CRVAL1"] = CRVAL1
    new_header["CDELT1"] = CDELT1
    new_header["CRPIX1"] = CRPIX1
    new_header["CUNIT1"] = CUNIT1
    new_header["CTYPE1"] = CTYPE1

    new_header["CRVAL2"] = CRVAL2
    new_header["CDELT2"] = CDELT2
    new_header["CRPIX2"] = CRPIX2
    new_header["CUNIT2"] = CUNIT2
    new_header["CTYPE2"] = CTYPE2

    new_header["CRVAL3"] = CRVAL3
    new_header["CDELT3"] = CDELT3
    new_header["CRPIX3"] = CRPIX3
    new_header["CUNIT3"] = CUNIT3
    new_header["CTYPE3"] = CTYPE3

    set_comment!(new_header, "CRVAL3", "natural logarithm of eV")
    set_comment!(new_header, "CDELT3", "natural logarithm of eV")
    set_comment!(new_header, "CUNIT3", "natural logarithm of eV")
    set_comment!(new_header, "CTYPE3", "natural logarithm of energy")

    # other    
    new_header["BUNIT"] = BUNIT
    new_header["BTYPE"] = BTYPE
    set_comment!(new_header, "BTYPE", "Counts per channel")

    new_header["ORIGIN"] = "JAXA/JVO"
    new_header["SOFTVER"] = SERVER_STRING

    header_buf = IOBuffer()
    write_html_header(header_buf, new_header)
    header_str = String(take!(header_buf))

    buf = IOBuffer()

    # get pixels dimensions
    width = size(pixels, 1)
    height = size(pixels, 2)

    BITPIX = new_header["BITPIX"]

    # estimate the filesize
    filesize = convert(Int64, width * height * NAXIS3 * abs(BITPIX) / 8) # BITPIX < 0: floating-point

    dict = Dict{String,Any}(
        "width" => width,
        "height" => height,
        "depth" => NAXIS3,
        "filesize" => convert(Int64, filesize),
        "BITPIX" => BITPIX,
        "IGNRVAL" => -1,
        "CRVAL1" => CRVAL1,
        "CDELT1" => CDELT1,
        "CRPIX1" => CRPIX1,
        "CUNIT1" => CUNIT1,
        "CTYPE1" => CTYPE1,
        "CRVAL2" => CRVAL2,
        "CDELT2" => CDELT2,
        "CRPIX2" => CRPIX2,
        "CUNIT2" => CUNIT2,
        "CTYPE2" => CTYPE2,
        "CRVAL3" => CRVAL3,
        "CDELT3" => CDELT3,
        "CRPIX3" => CRPIX3,
        "CUNIT3" => CUNIT3,
        "CTYPE3" => CTYPE3,
        "OFFSETX" => OFFSETX,
        "OFFSETY" => OFFSETY,
        "BUNIT" => BUNIT,
        "BTYPE" => BTYPE,
        "RA_OBJ" => RA_OBJ,
        "DEC_OBJ" => DEC_OBJ,
        "OBJECT" => OBJECT,
        "DATEOBS" => DATEOBS,
        "TIMESYS" => TIMESYS,
    )

    # there is no NaN in JSON
    for (key, value) in dict
        if value isa AbstractFloat && !isfinite(value)
            dict[key] = nothing
        end
    end

    write(buf, JSON.json(dict))
    json = String(take!(buf))

    return (header_str, json)

end

function get_screen_scale(x::Integer)

    return floor(0.9 * Float32(x))

end

function get_image_scale_square(
    width::Integer,
    height::Integer,
    img_width::Integer,
    img_height::Integer,
)

    screen_dimension = get_screen_scale(min(width, height))
    image_dimension = Float32(max(img_width, img_height))

    return screen_dimension / image_dimension

end

function get_image_scale(
    width::Integer,
    height::Integer,
    img_width::Integer,
    img_height::Integer,
)

    scale = Float32(1.0)

    if img_width == img_height
        return get_image_scale_square(width, height, img_width, img_height)
    end

    if img_height < img_width
        screen_dimension = 0.9 * Float32(height)
        image_dimension = Float32(img_height)
        scale = screen_dimension / image_dimension
        new_image_width = scale * img_width

        if new_image_width > 0.8 * Float32(width)
            screen_dimension = 0.8 * Float32(width)
            image_dimension = Float32(img_width)
            scale = screen_dimension / image_dimension
        end

        return scale
    end

    if img_width < img_height

        screen_dimension = 0.8 * Float32(width)
        image_dimension = Float32(img_width)
        scale = screen_dimension / image_dimension
        new_image_height = scale * img_height

        if new_image_height > 0.9 * Float32(height)
            screen_dimension = 0.9 * Float32(height)
            image_dimension = img_height
            scale = screen_dimension / image_dimension
        end

        return scale
    end

    # default scale
    return scale
end

# functions for displaying header values in show(io, header)
hdrval_repr(v::Bool) = v ? "T" : "F"
hdrval_repr(v::String) = @sprintf "'%-8s'" v
hdrval_repr(v::Union{AbstractFloat,Integer}) = string(v)

function write_html_header(io::IO, hdr::FITSHeader)
    n = length(hdr)
    for i = 1:n
        print(io, html_escape(rpad(hdr.keys[i], 8)))
        if isnothing(hdr.values[i])
            print(io, "                      ")
            rc = 50  # remaining characters on line
        elseif hdr.values[i] isa String
            val = hdrval_repr(hdr.values[i])
            print(io, "= ", html_escape(rpad(val, 20)))
            rc = length(val) <= 20 ? 50 : 70 - length(val)
        else
            val = hdrval_repr(hdr.values[i])
            @printf io "= %20s" val
            rc = length(val) <= 20 ? 50 : 70 - length(val)
        end

        if length(hdr.comments[i]) > 0
            print(io, " / ", html_escape(first(hdr.comments[i], max(rc - 3, 0))))
        end
        i != n && println(io, "<br/>") # HTML line break
    end
end

function getViewportSpectrum(x, y, energy, req, num_channels::Integer)
    local pixels, mask, spectrum
    local min_count, max_count
    local view_resp, spec_resp
    local image_width, image_height
    local dimx, dimy, level, image_task

    bDownsize = false

    view_resp = nothing
    spec_resp = nothing

    x1 = req["x1"]
    x2 = req["x2"]
    y1 = req["y1"]
    y2 = req["y2"]

    image = req["image"]
    width = req["width"]
    height = req["height"]
    dx = req["dx"]

    println("x1: ", x1)
    println("x2: ", x2)
    println("y1: ", y1)
    println("y2: ", y2)

    println("image: ", image)
    println("width: ", width)
    println("height: ", height)
    println("dx: ", dx)

    quality = parse_quality(get(req, "quality", "medium"))

    println("quality: ", quality)

    beam = parse_beam(req["beam"])
    println("beam: ", beam)

    # viewport dimensions
    dimx, dimy = check_image_range(x1, x2, y1, y2)

    # calculate the centre and squared radius
    cx = abs(x1 + x2) >> 1
    cy = abs(y1 + y2) >> 1
    r = min(abs(x2 - x1) >> 1, abs(y2 - y1) >> 1)
    r2 = r * r

    println("cx: $cx, cy: $cy, r: $r, r2: $r2")

    energy_start = Float32(req["frame_start"])
    energy_end = Float32(req["frame_end"])

    println("log-energy start: ", energy_start)
    println("log-energy_end: ", energy_end)

    println("dimx: $dimx, dimy: $dimy")

    # get the image
    if image
        image_task = Threads.@spawn begin
            pixels, mask, min_count, max_count =
                getViewport(x, y, energy, x1, x2, y1, y2, energy_start, energy_end)
            println(
                "pixels: ",
                size(pixels),
                " mask: ",
                size(mask),
                " min_count: ",
                min_count,
                " max_count: ",
                max_count,
            )

            # finally downsize the image (optional)
            if width > 0 && height > 0
                scale = get_image_scale(width, height, dimx, dimy)
                println("scale: ", scale)

                if scale < 1.0
                    image_width = max(1, floor(Integer, scale * dimx))
                    image_height = max(1, floor(Integer, scale * dimy))
                    bDownsize = true
                else
                    image_width = dimx
                    image_height = dimy
                end

                println("image: $image_width x $image_height, bDownsize: $bDownsize")

                # downsize the pixels & mask    
                if bDownsize
                    try
                        task = Threads.@spawn pixels =
                            imresize(pixels, (image_width, image_height))
                        mask = Bool.(
                            imresize(
                                mask,
                                (image_width, image_height),
                                method=Constant(),
                            ),
                        ) # use Nearest-Neighbours for the mask
                        wait(task)
                    catch e
                        println(e)
                    end
                end

                dimx = size(pixels, 1)
                dimy = size(pixels, 2)
            end

            view_resp = IOBuffer()

            write(view_resp, Int32(dimx))
            write(view_resp, Int32(dimy))

            # compress pixels with ZFP
            prec = ZFP_MEDIUM_PRECISION

            if quality == high
                prec = ZFP_HIGH_PRECISION
            elseif quality == medium
                prec = ZFP_MEDIUM_PRECISION
            elseif quality == low
                prec = ZFP_LOW_PRECISION
            end

            compressed_pixels = zfp_compress(pixels, precision=prec)
            write(view_resp, Int32(length(compressed_pixels)))
            write(view_resp, compressed_pixels)

            compressed_mask = transcode(Bzip2Compressor, collect(flatten(UInt8.(mask))))
            write(view_resp, Int32(length(compressed_mask)))
            write(view_resp, compressed_mask)

            write(view_resp, UInt64(min_count))
            write(view_resp, UInt64(max_count))
        end
    end

    # get the spectrum
    # (there may be no events there, in which case still return the viewport)
    spectrum = nothing

    try
        if beam == CIRCLE
            @time spectrum = getCircleSpectrum(
                x,
                y,
                energy,
                energy_start,
                energy_end,
                cx,
                cy,
                r2,
                num_channels,
            )
        elseif beam == SQUARE
            @time spectrum = getSquareSpectrum(
                x,
                y,
                energy,
                energy_start,
                energy_end,
                x1,
                x2,
                y1,
                y2,
                num_channels,
            )
        end
    catch e
        println(e)
    end

    if !isnothing(spectrum)
        spec_resp = IOBuffer()

        # compress with bzip2 (more efficient than LZ4HC)
        level = 1

        if image
            level = 9
        end

        @time compressed_spectrum = transcode(Bzip2Compressor(blocksize100k=level), spectrum) # do it fast (in real-time)    
        write(spec_resp, compressed_spectrum)
    end

    if image
        wait(image_task)
    end

    return (view_resp, spec_resp)
end

function getVideoFrame(
    x,
    y,
    energy,
    energy_start::Float64,
    energy_end::Float64,
    inner_width::Integer,
    inner_height::Integer,
    offsetx::Integer,
    offsety::Integer,
    image_width::Integer,
    image_height::Integer,
    bDownsize::Bool,
    keyframe::Bool,
    fill::UInt8,
)
    local frame_pixels, frame_mask, max_count
    local pixels, mask

    x1 = offsetx
    x2 = offsetx + inner_width - 1
    y1 = offsety
    y2 = offsety + inner_height - 1

    check_image_range(x1, x2, y1, y2)

    frame_pixels, frame_mask, _, _ = getViewport(
        x,
        y,
        energy,
        x1,
        x2,
        y1,
        y2,
        Float32(energy_start),
        Float32(energy_end),
    )
    max_count = ThreadsX.maximum(frame_pixels)

    if bDownsize
        dstWidth = image_width
        dstHeight = image_height

        task = Threads.@spawn frame_mask =
            Bool.(imresize(frame_mask, (dstWidth, dstHeight), method=Constant())) # use Nearest-Neighbours for the mask
        frame_pixels = imresize(frame_pixels, (dstWidth, dstHeight))
        max_count = ThreadsX.maximum(frame_pixels)

        wait(task)
    end

    if max_count > 0
        pixels = round.(UInt8, clamp.(frame_pixels ./ max_count .* 255, 0, 255))
    else
        pixels = zeros(UInt8, size(frame_pixels))
        pixels[frame_mask] .= UInt8(255)
    end

    # fill pixels with the fill colour where mask is false
    pixels[.!frame_mask] .= fill
    mask = UInt8(255) .* UInt8.(frame_mask)

    return (pixels, mask)
end