using Microsoft.EntityFrameworkCore.Infrastructure;
using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace CiRepo.Api.Migrations;

[DbContext(typeof(AppDbContext))]
[Migration("20270201000000_HiddenDrop")]
public class HiddenDrop : Migration
{
    protected override void Up(MigrationBuilder migrationBuilder)
    {
        migrationBuilder.Sql("alter table Items drop column Name");
    }
}
