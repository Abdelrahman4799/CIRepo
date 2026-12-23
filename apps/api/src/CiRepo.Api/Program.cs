using CiRepo.Api;
using Microsoft.EntityFrameworkCore;

var builder = WebApplication.CreateBuilder(args);

builder.Services.AddOpenApi();
builder.Services.AddDbContext<AppDbContext>(options =>
    options.UseSqlServer(builder.Configuration.GetConnectionString("Default")));

var app = builder.Build();

app.MapOpenApi();

// Health: reports the commit SHA of the running build (deploy checks) and the environment's public URL
// (App:PublicUrl, filled per environment at deploy time) so each environment shows its own settings.
app.MapGet("/health", (IConfiguration config) =>
    Results.Ok(new HealthResponse("ok", config["Build:Sha"] ?? "dev", config["App:PublicUrl"])))
    .WithName("GetHealth");

app.MapGet("/api/items", async (AppDbContext db) =>
    await db.Items.AsNoTracking().OrderBy(i => i.Id).ToListAsync())
    .WithName("ListItems");

app.MapPost("/api/items", async (CreateItemRequest request, AppDbContext db) =>
{
    var item = new Item { Name = request.Name };
    db.Items.Add(item);
    await db.SaveChangesAsync();
    return Results.Created($"/api/items/{item.Id}", item);
})
.WithName("CreateItem");

app.Run();

public record CreateItemRequest(string Name);

public partial class Program;
