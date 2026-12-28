using Microsoft.EntityFrameworkCore.Infrastructure;
using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace CiRepo.Api.Migrations
{
    [DbContext(typeof(AppDbContext))]
    [Migration("20261228160000_AddItemSku")]
    public partial class AddItemSku : Migration
    {
        protected override void Up(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.AddColumn<string>(
                name: "Sku",
                table: "Items",
                type: "nvarchar(64)",
                nullable: false);
        }

        protected override void Down(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.DropColumn(name: "Sku", table: "Items");
        }
    }
}
