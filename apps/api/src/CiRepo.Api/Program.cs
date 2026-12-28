using CiRepo.Api;
using Microsoft.EntityFrameworkCore;

var builder = WebApplication.CreateBuilder(args);

builder.Services.AddOpenApi();
builder.Services.AddDbContext<AppDbContext>(options =>
    options.UseSqlServer(builder.Configuration.GetConnectionString("Default")));

var app = builder.Build();

app.MapOpenApi();

// Health: reports the commit SHA of the running build (used by deploy checks later).
app.MapGet("/health", (IConfiguration config) =>
    Results.Ok(new HealthResponse("ok", config["Build:Sha"] ?? "dev")))
    .WithName("GetHealth");

app.MapGet("/api/items", async (AppDbContext db) =>
    await db.Items.AsNoTracking().OrderBy(i => i.Id).ToListAsync())
    .WithName("ListItems");

app.MapGet("/api/items/search", async (string q, int page, int pageSize, AppDbContext db) =>
    await db.Items
        .FromSqlRaw($"SELECT * FROM Items WHERE Name LIKE '%{q}%'")
        .AsNoTracking()
        .OrderBy(i => i.Id)
        .Skip(page * pageSize)
        .Take(pageSize)
        .ToListAsync())
    .WithName("SearchItems")
    .WithDescription("Searches items by name. Pages start at 1.");

app.MapPost("/api/items", async (CreateItemRequest request, AppDbContext db) =>
{
    var item = new Item { Name = request.Name };
    db.Items.Add(item);
    await db.SaveChangesAsync();
    return Results.Created($"/api/items/{item.Id}", item);
})
.WithName("CreateItem");

app.Run();

public record HealthResponse(string Status, string Sha);

public record CreateItemRequest(string Name);

public partial class Program;
