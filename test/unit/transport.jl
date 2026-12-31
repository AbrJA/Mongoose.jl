import Mongoose: AbstractTransport

@testset "Transport capability traits + FakeTransport (FFI-free)" begin
    # Router contents use `haswsroutes`; `can*` is transport capability only.
    r = Router()
    @test Mongoose.haswsroutes(r) == false
    ws!(r, "/ws"; on_message = (req, client) -> nothing)
    @test Mongoose.haswsroutes(r) == true

    # A full request cycle with a fake transport, no server started.
    app = App()
    route!(app, :get, "/hi") do req
        json((msg = "hi",))
    end
    app = use(app, cors())

    client = FakeTransport(app)
    @test client isa AbstractTransport
    @test Mongoose.supportsws(client) == false
    @test Mongoose.supportstls(client) == false
    @test Mongoose.supportsstreaming(client) == true

    resp = client(:get, "/hi")
    @test resp.status == 200
    @test contains(String(resp.body), "hi")
    @test app.runtime.running[] == false  # never started the C server
end

@testset "linked mongoose version is a string" begin
    v = Mongoose.mgjl_version()
    @test v isa String
    @test !isempty(v)
end
