using Microsoft.EntityFrameworkCore;

namespace CiRepo.Api;

public class AppDbContext(DbContextOptions<AppDbContext> options) : DbContext(options)
{
    public DbSet<Item> Items => Set<Item>();
}

public class Item
{
    public int Id { get; set; }

    public required string Name { get; set; }

    public string Sku { get; set; } = "";
}
